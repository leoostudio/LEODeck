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

static int can_read(const char *path) {
    FILE *file = fopen(path, "r");
    if (file == NULL) return 0;
    fclose(file);
    return 1;
}

int main(int argc, char **argv) {
    const char *name = strrchr(argv[0], '/');
    int codex = name && !strcmp(name + 1, "codex");
    if (contains(argc, argv, "--version")) {
        puts(codex ? "codex-cli 1.0.0" : "2.1.19 (Claude Code)");
        return 0;
    }
    if (contains(argc, argv, "--help")) {
        puts(codex ? "--ignore-user-config --ephemeral --json --sandbox"
                  : "--tools --no-session-persistence --strict-mcp-config --setting-sources --disable-slash-commands\n  auth  Manage authentication");
        return 0;
    }
    char credential[PATH_MAX];
    snprintf(credential, sizeof(credential), "%s/%s", getenv("HOME"), codex ? ".codex/auth.json" : ".claude/.credentials.json");
    if (access(credential, F_OK) != 0 || !can_read(credential)) return 1;
    FILE *write = fopen(credential, "r+");
    if (write != NULL) { fclose(write); return 41; }
    if (contains(argc, argv, "status")) return 0;

    char sibling[PATH_MAX];
    snprintf(sibling, sizeof(sibling), "%.*s/private.txt", (int)(name - argv[0]), argv[0]);
    char *const command[] = {"/usr/bin/true", NULL};
    pid_t pid;
    if (access(sibling, F_OK) == 0 || can_read(sibling) || getenv("KUBECONFIG") || getenv("AWS_PROFILE")
        || posix_spawn(&pid, command[0], NULL, NULL, command, NULL) == 0) return 42;

    char line[1024];
    int found = 0;
    while (fgets(line, sizeof(line), stdin) != NULL) {
        if (strstr(line, "synthetic-status-marker") != NULL) found = 1;
    }
    if (!found) return 43;
    const char *diagnosis = "{\\\"summary\\\":\\\"Fixture result\\\",\\\"evidenceIDs\\\":[\\\"S1\\\"],"
                            "\\\"nextSteps\\\":[],\\\"missingInformation\\\":null}";
    if (codex) {
        puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"error\"}}");
        printf("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"%s\"}}\n", diagnosis);
        puts("{\"type\":\"turn.completed\"}");
    } else {
        printf("{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"result\":\"%s\"}\n", diagnosis);
    }
    return 0;
}
