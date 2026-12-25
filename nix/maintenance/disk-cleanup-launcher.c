#include <dirent.h>
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* Opening the app in Finder requests access without running cleanup. */
static int check_access(void) {
    const char *home = getenv("HOME");
    if (!home || chdir(home) == -1) {
        fputs("Cannot open the login user's home directory.\n", stderr);
        return EXIT_FAILURE;
    }
    DIR *dir = opendir("code");
    if (!dir) {
        perror("Open ~/code");
        return EXIT_FAILURE;
    }
    errno = 0;
    struct dirent *entry = readdir(dir);
    int error = entry ? 0 : errno;
    closedir(dir);
    if (error) {
        fprintf(stderr, "Read ~/code: %s\n", strerror(error));
        return EXIT_FAILURE;
    }
    puts("Homelab Disk Cleanup can read ~/code.");
    return EXIT_SUCCESS;
}

int main(int argc, char **argv) {
    if (argc == 1)
        return check_access();
    if (argc != 2 || strcmp(argv[1], "--scheduled") != 0) {
        fputs("Usage: HomelabDiskCleanup [--scheduled]\n", stderr);
        return EXIT_FAILURE;
    }

    /* Remain the responsible application while its maintenance script runs. */
    char *command[] = {"/bin/zsh", "/etc/homelab/source/maintenance/disk-cleanup.sh", "--scheduled", NULL};
    pid_t child;
    int error = posix_spawn(&child, command[0], NULL, NULL, command, environ);
    if (error) {
        fprintf(stderr, "Start disk cleanup: %s\n", strerror(error));
        return EXIT_FAILURE;
    }
    int status;
    while (waitpid(child, &status, 0) == -1) {
        if (errno != EINTR) {
            perror("Wait for disk cleanup");
            return EXIT_FAILURE;
        }
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
