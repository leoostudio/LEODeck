#ifndef AI_CLI_DNS_H
#define AI_CLI_DNS_H

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int matches_permission(int result, int error, int allowed) {
    return allowed ? result == 0 : result < 0 && (error == EPERM || error == EACCES);
}

static int check_mdns_permissions(int allowed) {
    struct sockaddr_un address = {
        .sun_family = AF_UNIX,
        .sun_path = "/private/var/run/mDNSResponder"
    };
    const char *paths[] = {"/var/run/mDNSResponder", address.sun_path};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); ++i) {
        int result = access(paths[i], F_OK);
        if (!matches_permission(result, errno, allowed)) {
            fprintf(stderr, "Unexpected DNS socket path access: %s (expected %s)\n",
                    paths[i], allowed ? "allowed" : "denied");
            return 0;
        }
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    int result = fd < 0 ? fd : connect(fd, (struct sockaddr *)&address, SUN_LEN(&address));
    int error = errno;
    if (fd >= 0) close(fd);
    if (!matches_permission(result, error, allowed)) {
        fprintf(stderr, "Unexpected DNS socket connection result (expected %s)\n",
                allowed ? "allowed" : "denied");
        return 0;
    }
    return 1;
}

#endif
