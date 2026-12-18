#include "ai-cli-dns.h"
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 4 || strcmp(argv[1], "one argument; $literal") != 0)
        return 10;
    if (getenv("KUBECONFIG") || getenv("AWS_PROFILE") || getenv("OPENAI_API_KEY") || getenv("LEODECK_CLI_SANDBOX_REQUIRED"))
        return 11;
    if (!check_mdns_permissions(0)) return 19;
    char working_directory[128];
    if (!getcwd(working_directory, sizeof(working_directory)) || strcmp(working_directory, "/") != 0)
        return 12;
    const char *model_path = !strncmp(argv[2], "--model=", 8) ? argv[2] + 8 : argv[2];
    FILE *model = fopen(model_path, "rb");
    char header[4];
    if (!model || fread(header, 1, sizeof(header), model) != sizeof(header) || memcmp(header, "GGUF", 4) != 0)
        return 13;
    fclose(model);
    int denied_file = open(argv[3], O_RDONLY);
    if (denied_file >= 0 || (errno != EPERM && errno != EACCES))
        return 14;
    int denied_write = open(model_path, O_WRONLY);
    if (denied_write >= 0 || (errno != EPERM && errno != EACCES))
        return 15;

    int local_socket = socket(AF_INET, SOCK_STREAM, 0);
    if (local_socket >= 0) {
        struct sockaddr_in address = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
        if (bind(local_socket, (struct sockaddr *)&address, sizeof(address)) == 0 || (errno != EPERM && errno != EACCES))
            return 16;
        close(local_socket);
    } else if (errno != EPERM && errno != EACCES) {
        return 16;
    }

    pid_t child = fork();
    if (child == 0)
        _exit(0);
    if (child > 0) {
        waitpid(child, NULL, 0);
        return 17;
    }
    if (errno != EPERM && errno != EACCES)
        return 17;

    char input[32768] = {0};
    size_t length = fread(input, 1, sizeof(input) - 1, stdin);
    if (length == 0 || !strstr(input, "[SYSTEM]") || !strstr(input, "[USER]")
        || !(strstr(input, "synthetic-status-marker") || strstr(input, "sample-pod"))
        || strstr(input, "excluded-warning-marker"))
        return 18;
    if (strstr(input, "probe-unknown-option")) {
        fputs("unknown option: sensitive-content", stderr);
        return 2;
    }
    if (strstr(input, "probe-model-load")) {
        fputs("failed to load model: sensitive-content", stderr);
        return 3;
    }
    if (strstr(input, "probe-empty")) return 0;
    if (strstr(input, "probe-text")) {
        puts("sensitive-content");
        return 0;
    }
    if (strstr(input, "probe-long")) {
        for (int i = 0; i < 140000; ++i) putchar('x');
        return 0;
    }
    puts("{\"summary\":\"Pod remains pending.\",\"evidenceIDs\":[\"S1\"],\"nextSteps\":[],\"missingInformation\":null}");
    return 0;
}
