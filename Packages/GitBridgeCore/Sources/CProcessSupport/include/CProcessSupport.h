#ifndef GIB_PROCESS_H
#define GIB_PROCESS_H
#include <sys/types.h>
#include <stddef.h>
typedef struct { pid_t pid; int input; int output; int error; } GIBChild;
int gib_spawn(const char *executable, char *const argv[], char *const envp[], const char *cwd, GIBChild *child);
int gib_wait(pid_t pid, int *status);
int gib_signal_group(pid_t pid, int signal);
ssize_t gib_write(int fd, const void *buffer, size_t count);
int gib_exit_code(int status);
#endif
