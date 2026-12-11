/* Regression fixture for the ARM fork TLS inheritance bug.
 *
 * A plain fork must leave the child with the parent's TLS pointer. The child
 * below touches errno immediately, so a NULL TPIDRURO faults before exec.
 */
#include <errno.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

int main(void) {
    pid_t child = fork();
    if (child < 0) {
        perror("fork");
        return 2;
    }
    if (child == 0) {
        errno = ENOENT;
        _exit(errno == ENOENT ? 0 : 3);
    }
    int status = 0;
    if (waitpid(child, &status, 0) != child) return 4;
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return 5;
    puts("tls-fork: child inherited the TLS pointer");
    return 0;
}
