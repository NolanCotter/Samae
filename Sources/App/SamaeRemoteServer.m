// SPDX-License-Identifier: GPL-3.0-only
#import "SamaeRemoteServer.h"

#include <arpa/inet.h>
#include <crt_externs.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static pthread_mutex_t gServerLock = PTHREAD_MUTEX_INITIALIZER;
static int gServerStarted = 0;

typedef struct {
    int fd;
    char token[80];
} SamaeRemoteServerContext;

static int read_auth_line(int fd, char *buffer, size_t capacity) {
    size_t used = 0;
    while (used + 1 < capacity) {
        char byte = 0;
        ssize_t count = read(fd, &byte, 1);
        if (count != 1) return -1;
        if (byte == '\n') break;
        if (byte != '\r') buffer[used++] = byte;
    }
    buffer[used] = '\0';
    return 0;
}

static void handle_client(int client, const char *token) {
    char line[256];
    if (read_auth_line(client, line, sizeof(line)) != 0) {
        close(client);
        return;
    }

    char expected[96];
    snprintf(expected, sizeof(expected), "AUTH %s", token);
    if (strcmp(line, expected) != 0) {
        close(client);
        return;
    }

    posix_spawn_file_actions_t actions;
    int rc = posix_spawn_file_actions_init(&actions);
    int initialized = rc == 0;
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, client, STDIN_FILENO);
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, client, STDOUT_FILENO);
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, client, STDERR_FILENO);

    pid_t pid = 0;
    char *argv[] = { "/bin/sh", "-i", NULL };
    if (rc == 0) rc = posix_spawn(&pid, "/bin/sh", &actions, NULL, argv, *_NSGetEnviron());
    if (initialized) posix_spawn_file_actions_destroy(&actions);

    if (rc == 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    } else {
        const char message[] = "could not start shell\n";
        (void)write(client, message, sizeof(message) - 1);
    }
    close(client);
}

static void *server_thread(void *opaque) {
    SamaeRemoteServerContext *context = opaque;
    int server = context->fd;
    char token[sizeof(context->token)];
    strlcpy(token, context->token, sizeof(token));
    free(context);

    signal(SIGPIPE, SIG_IGN);
    for (;;) {
        int client = accept(server, NULL, NULL);
        if (client < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int one = 1;
        (void)setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        handle_client(client, token);
    }
    close(server);
    return NULL;
}

int SamaeRemoteServerStart(const char *token, uint16_t port) {
    if (token == NULL || token[0] == '\0') return EINVAL;

    pthread_mutex_lock(&gServerLock);
    if (gServerStarted) {
        pthread_mutex_unlock(&gServerLock);
        return 0;
    }

    int server = socket(AF_INET, SOCK_STREAM, 0);
    if (server < 0) {
        int error = errno;
        pthread_mutex_unlock(&gServerLock);
        return error;
    }
    int one = 1;
    (void)setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_len = sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    address.sin_port = htons(port);
    if (bind(server, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(server, 2) != 0) {
        int error = errno;
        close(server);
        pthread_mutex_unlock(&gServerLock);
        return error;
    }

    SamaeRemoteServerContext *context = calloc(1, sizeof(*context));
    if (context == NULL) {
        close(server);
        pthread_mutex_unlock(&gServerLock);
        return ENOMEM;
    }
    context->fd = server;
    strlcpy(context->token, token, sizeof(context->token));

    pthread_t thread;
    int error = pthread_create(&thread, NULL, server_thread, context);
    if (error != 0) {
        free(context);
        close(server);
        pthread_mutex_unlock(&gServerLock);
        return error;
    }
    pthread_detach(thread);
    gServerStarted = 1;
    pthread_mutex_unlock(&gServerLock);
    return 0;
}
