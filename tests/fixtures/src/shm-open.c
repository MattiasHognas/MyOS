/* POSIX shared memory as a program uses it, through its C library:
 * shm_open makes a name in /dev/shm, ftruncate sizes it, mmap maps it
 * shared; a child made by fork opens the name and maps it again, and
 * each sees the other's writes; shm_unlink takes the name away, and a
 * second shm_open of it is ENOENT. Built against glibc (dynamic) and
 * musl (static).
 *
 * Prints "shm_open: shared" and exits with 0, or says which step failed
 * and exits with its number.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define SIZE 8192

static int fail(int step, const char *what) {
    printf("shm_open: %s failed: %s\n", what, strerror(errno));
    return step;
}

int main(void) {
    char name[64];
    snprintf(name, sizeof name, "/shm-open-%d", (int)getpid());
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return fail(1, "shm_open");
    if (shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600) >= 0 || errno != EEXIST) return fail(2, "a second shm_open with O_EXCL");
    if (ftruncate(fd, SIZE) != 0) return fail(3, "ftruncate");
    char *mine = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mine == MAP_FAILED) return fail(4, "mmap");
    strcpy(mine, "parent");

    pid_t child = fork();
    if (child < 0) return fail(5, "fork");
    if (child == 0) {
        int cfd = shm_open(name, O_RDWR, 0);
        if (cfd < 0) _exit(fail(6, "shm_open in the child"));
        char *theirs = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, cfd, 0);
        if (theirs == MAP_FAILED) _exit(fail(7, "mmap in the child"));
        if (strcmp(theirs, "parent") != 0) _exit(fail(8, "the parent's write, seen in the child"));
        strcpy(theirs + 4096, "child");
        _exit(0);
    }
    int status = -1;
    if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        printf("shm_open: the child ended with %d\n", status);
        return WIFEXITED(status) ? WEXITSTATUS(status) : 9;
    }
    if (strcmp(mine + 4096, "child") != 0) return fail(10, "the child's write, seen in the parent");
    if (shm_unlink(name) != 0) return fail(11, "shm_unlink");
    if (shm_open(name, O_RDWR, 0) >= 0 || errno != ENOENT) return fail(12, "shm_open after shm_unlink");
    if (strcmp(mine + 4096, "child") != 0) return fail(13, "the memory after shm_unlink");
    printf("shm_open: shared\n");
    return 0;
}
