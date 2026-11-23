#include "CProcessSupport.h"
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <signal.h>
#include <errno.h>
#include <sys/wait.h>
#include <pthread.h>

static pthread_once_t init_once = PTHREAD_ONCE_INIT;
static void ignore_sigpipe(void) { signal(SIGPIPE, SIG_IGN); }

int gib_spawn(const char *executable, char *const argv[], char *const envp[], const char *cwd, GIBChild *child) {
    pthread_once(&init_once, ignore_sigpipe);
    int in[2] = {-1, -1}, out[2] = {-1, -1}, err[2] = {-1, -1};
    int result = 0;
    if (pipe(in) || pipe(out) || pipe(err)) { result = errno; goto cleanup; }
    for (int i = 0; i < 2; i++) {
        fcntl(in[i], F_SETFD, FD_CLOEXEC);
        fcntl(out[i], F_SETFD, FD_CLOEXEC);
        fcntl(err[i], F_SETFD, FD_CLOEXEC);
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawnattr_setpgroup(&attributes, 0);
    posix_spawn_file_actions_adddup2(&actions, in[0], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, err[1], STDERR_FILENO);
    if (cwd) result = posix_spawn_file_actions_addchdir_np(&actions, cwd);
    if (!result) result = posix_spawn(&child->pid, executable, &actions, &attributes, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    if (result) goto cleanup;
    close(in[0]); close(out[1]); close(err[1]);
    child->input = in[1]; child->output = out[0]; child->error = err[0];
    return 0;
cleanup:
    for (int i = 0; i < 2; i++) {
        if (in[i] >= 0) close(in[i]);
        if (out[i] >= 0) close(out[i]);
        if (err[i] >= 0) close(err[i]);
    }
    return result;
}

int gib_wait(pid_t pid, int *status) {
    int result;
    do { result = waitpid(pid, status, 0); } while (result < 0 && errno == EINTR);
    return result < 0 ? errno : 0;
}
int gib_signal_group(pid_t pid, int signal_number) { return kill(-pid, signal_number); }
ssize_t gib_write(int fd, const void *buffer, size_t count) {
    ssize_t result;
    do { result = write(fd, buffer, count); } while (result < 0 && errno == EINTR);
    return result;
}
int gib_exit_code(int status) {
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 255;
}
