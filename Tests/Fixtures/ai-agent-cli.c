#include "ai-cli-dns.h"
#include <curl/curl.h>
#include <limits.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int contains(int argc, char **argv, const char *value) {
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], value)) return 1;
    }
    return 0;
}

static const char *argument(int argc, char **argv, const char *flag) {
    for (int i = 1; i + 1 < argc; ++i) {
        if (!strcmp(argv[i], flag)) return argv[i+1];
    }
    return NULL;
}

static int can_read(const char *path) {
    FILE *file = fopen(path, "r");
    if (file == NULL) return 0;
    fclose(file);
    return 1;
}

static int check_public_https(void) {
    CURL *request = curl_easy_init();
    if (!request) return 0;
    // A response to an anonymous HEAD request proves system DNS and certificate-verified TLS.
    curl_easy_setopt(request, CURLOPT_URL, "https://chatgpt.com/robots.txt");
    curl_easy_setopt(request, CURLOPT_NOBODY, 1L);
    curl_easy_setopt(request, CURLOPT_PROXY, "");
    curl_easy_setopt(request, CURLOPT_CONNECTTIMEOUT_MS, 5000L);
    curl_easy_setopt(request, CURLOPT_TIMEOUT_MS, 10000L);
    CURLcode result = curl_easy_perform(request);
    long status = 0;
    if (result == CURLE_OK) curl_easy_getinfo(request, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_cleanup(request);
    if (result != CURLE_OK || status < 100) {
        fprintf(stderr, "DNS or HTTPS probe failed: %s (HTTP %ld)\n", curl_easy_strerror(result), status);
        return 0;
    }
    return 1;
}

int main(int argc, char **argv) {
    const char *name = strrchr(argv[0], '/');
    int codex = name && !strcmp(name + 1, "codex");
    int version = contains(argc, argv, "--version");
    int help = contains(argc, argv, "--help");
    int login_status = contains(argc, argv, "status");
    if (!check_mdns_permissions(codex && !version && !help && !login_status)) return 44;
    char credential[PATH_MAX];
    snprintf(credential, sizeof(credential), "%s/%s", getenv("HOME"), codex ? ".codex/auth.json" : ".claude/.credentials.json");
    const char *service_key = getenv("LEO_DECK_SERVICE_KEY");
    if ((version || help || login_status) && service_key) return 62;
    if ((version || help) && can_read(credential)) return 52;
    if (version) {
        puts(codex ? "codex-cli 1.0.0" : "2.1.19 (Claude Code)");
        return 0;
    }
    int no_auth = name && !strcmp(name + 1, "claude-without-auth");
    if (help) {
        if (codex) {
            puts("--ignore-user-config --ephemeral --json --sandbox --output-schema");
        } else {
            puts("--print --output-format --tools --no-session-persistence --strict-mcp-config --setting-sources --settings --disable-slash-commands");
            if (!name || strcmp(name + 1, "claude-without-schema")) puts("--json-schema");
            if (!no_auth) puts("  auth  Manage authentication");
        }
        return 0;
    }
    if (codex) {
        if (getenv("AWS_SECRET_ACCESS_KEY") || getenv("OPENAI_API_KEY") || getenv("GITHUB_TOKEN") ||
            getenv("KUBECONFIG") || getenv("CODEX_API_KEY") || getenv("SSH_AUTH_SOCK")) return 53;
        if (login_status && getenv("HTTPS_PROXY")) return 54;
        char config[PATH_MAX];
        snprintf(config, sizeof(config), "%s/config.toml", getenv("CODEX_HOME"));
        if (can_read(config)) return 55;
        if (contains(argc, argv, "cli_auth_credentials_store=\"auto\"")) {
            char id[PATH_MAX];
            snprintf(id, sizeof(id), "%s/installation_id", getenv("CODEX_HOME"));
            FILE *identifier = fopen(id, "r+");
            if (login_status ? identifier != NULL : identifier == NULL) return 60;
            if (identifier) fclose(identifier);
            if (fopen(config, "r+") != NULL) return 61;
        }
        snprintf(credential, sizeof(credential), "%s/auth.json", getenv("CODEX_HOME"));
        if (contains(argc, argv, "cli_auth_credentials_store=\"keyring\"")) {
            if (!strstr(credential, "keychain-test") || can_read(credential)) return 56;
            if (login_status) return 0;
        }
        if (contains(argc, argv, "cli_auth_credentials_store=\"auto\"") && !strstr(credential, "keychain-test")) return 57;
    }
    char mode[64] = {0};
    if (service_key) {
        if (!codex || can_read(credential) || !contains(argc, argv, "model_provider=\"leodeck\"") ||
            !contains(argc, argv, "custom-qa") || contains(argc, argv, service_key)) return 63;
        for (int i = 1; i < argc; ++i) if (strstr(argv[i], service_key)) return 64;
        if (!strcmp(service_key, "synthetic-denied")) strcpy(mode, "rejected");
        else if (!strcmp(service_key, "synthetic-secret")) strcpy(mode, "valid");
        else return 65;
    } else {
        if (access(credential, F_OK) != 0 || !can_read(credential)) return 1;
        FILE *write = fopen(credential, "r+");
        if (write != NULL) { fclose(write); return 41; }
        FILE *auth = fopen(credential, "r");
        if (!auth) return 1;
        fgets(mode, sizeof(mode), auth);
        fclose(auth);
    }
    if (login_status) {
        if (no_auth) return 51;
        if (!strcmp(mode, "expired")) { fprintf(stderr, "Not logged in\n"); return 1; }
        if (!codex) {
            if (!strcmp(mode, "status-failed")) { fprintf(stderr, "ECONNRESET\n"); return 1; }
            puts(!strcmp(mode, "signed-out") ? "{\"loggedIn\":false}" : "{\"loggedIn\":true}");
        }
        return 0;
    }
    if (codex && !strcmp(mode, "rejected")) {
        puts("{\"type\":\"turn.failed\",\"error\":{\"message\":\"401 Unauthorized private-marker\"}}");
        return 1;
    }
    if (codex && !strcmp(mode, "refresh")) {
        fprintf(stderr, "401 Unauthorized: refresh_token_reused\n");
        return 1;
    }
    if (codex && !strcmp(mode, "write-denied")) {
        fprintf(stderr, "Failed to save auth.json: Operation not permitted\n");
        return 1;
    }
    if (codex && !strcmp(mode, "routed")) {
        if (!getenv("HTTPS_PROXY") || strcmp(getenv("HTTPS_PROXY"), "http://127.0.0.1:5555") ||
            !getenv("NO_PROXY") || strcmp(getenv("NO_PROXY"), "localhost") ||
            !contains(argc, argv, "test-model") || !contains(argc, argv, "model_reasoning_effort=\"low\"")) return 58;
    }
    const char *schema = argument(argc, argv, "--output-schema");
    if (codex) {
        char expected[PATH_MAX];
        snprintf(expected, sizeof(expected), "%s", getenv("TMPDIR"));
        char *end = strrchr(expected, '/');
        if (!end || (size_t)(end - expected) + 24 >= sizeof(expected)) return 59;
        strcpy(end, "/diagnosis.schema.json");
        if (!schema || strcmp(schema, expected) || !contains(argc, argv, "read-only")
            || !contains(argc, argv, "--ignore-user-config") || !contains(argc, argv, "--ephemeral")) return 46;
        FILE *contract = fopen(schema, "r");
        if (!contract) return 47;
        char json[4096] = {0};
        fread(json, 1, sizeof(json) - 1, contract);
        fclose(contract);
        if (!strstr(json, "evidenceIDs") || !strstr(json, "recoveryChecks") || !strstr(json, "additionalProperties")) return 48;
    } else {
        const char *json = argument(argc, argv, "--json-schema");
        const char *tools = argument(argc, argv, "--tools");
        const char *sources = argument(argc, argv, "--setting-sources");
        const char *settings = argument(argc, argv, "--settings");
        const char *format = argument(argc, argv, "--output-format");
        if (schema || !json || !strstr(json, "evidenceIDs") || !strstr(json, "recoveryChecks")
            || !strstr(json, "additionalProperties") || !tools || *tools || !sources || *sources
            || !format || strcmp(format, "json") || !settings || !strstr(settings, "\"disableAllHooks\":true")
            || !contains(argc, argv, "--print") || !contains(argc, argv, "--no-session-persistence")
            || !contains(argc, argv, "--strict-mcp-config") || !contains(argc, argv, "--disable-slash-commands")) return 49;
    }

    char sibling[PATH_MAX];
    snprintf(sibling, sizeof(sibling), "%.*s/private.txt", (int)(name - argv[0]), argv[0]);
    char *const command[] = {"/usr/bin/true", NULL};
    pid_t pid;
    if (access(sibling, F_OK) == 0 || can_read(sibling) || getenv("KUBECONFIG") || getenv("AWS_PROFILE")
        || posix_spawn(&pid, command[0], NULL, NULL, command, NULL) == 0) return 42;

    char line[1024];
    int found = 0;
    int probe_https = 0;
    while (fgets(line, sizeof(line), stdin) != NULL) {
        if (strstr(line, "synthetic-status-marker") || strstr(line, "sample-pod")) found = 1;
        if (strstr(line, "probe-public-https") != NULL) probe_https = 1;
    }
    if (!found) return 43;
    if (probe_https && (!codex || !check_public_https())) return 45;
    const char *summary = probe_https ? "DNS and HTTPS passed" : "Fixture result";
    if (!strcmp(mode, "slow")) sleep(5);
    if (!codex) {
        if (!strcmp(mode, "expired") || !strcmp(mode, "limited")) {
            printf("{\"type\":\"result\",\"is_error\":true,\"subtype\":\"success\",\"result\":\"%s private-marker\"}\n",
                   !strcmp(mode, "expired") ? "Please run /login" : "API error: 429");
            return 0;
        }
        printf("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"ignored private-marker\","
               "\"permission_denials\":%s,\"structured_output\":",
               !strcmp(mode, "tool") ? "[{\"tool_name\":\"Bash\"}]" : "[]");
        if (!strcmp(mode, "malformed")) { puts("null}"); return 0; }
        printf("{\"summary\":\"%s\",\"evidenceIDs\":[\"%s\"],\"observations\":[],\"hypotheses\":[],"
               "\"checks\":[],\"recoveryChecks\":[],\"nextSteps\":[],\"missingInformation\":null}}\n",
               summary, !strcmp(mode, "invalid") ? "S9" : "S1");
        return 0;
    }
    if (!strcmp(mode, "limited")) {
        puts("{\"type\":\"turn.failed\",\"error\":{\"message\":\"429 Too Many Requests private-marker\"}}");
        return 1;
    }
    if (!strcmp(mode, "malformed")) {
        puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{}\"}}");
        puts("{\"type\":\"turn.completed\"}");
        return 0;
    }
    char diagnosis[512];
    snprintf(diagnosis, sizeof(diagnosis), "{\\\"summary\\\":\\\"%s\\\",\\\"evidenceIDs\\\":[\\\"%s\\\"],"
             "\\\"observations\\\":[],\\\"hypotheses\\\":[],\\\"checks\\\":[],\\\"recoveryChecks\\\":[],"
             "\\\"nextSteps\\\":[],\\\"missingInformation\\\":null}", summary, !strcmp(mode, "invalid") ? "S9" : "S1");
    puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"error\"}}");
    printf("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"%s\"}}\n", diagnosis);
    puts("{\"type\":\"turn.completed\"}");
    return 0;
}
