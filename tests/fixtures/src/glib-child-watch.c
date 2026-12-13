/*
 * GLib's watch of a child (g_child_watch_add), as a program of the
 * desktop's libraries waits for the processes it starts: GLib asks the
 * kernel for a pidfd of the child (pidfd_open), polls it in its main
 * loop and collects the child through it (waitid with P_PIDFD); where
 * there are no pidfds it installs a SIGCHLD handler instead. GLib is
 * loaded when the program runs (Debian's libglib2.0-0t64), so nothing of
 * it is needed to build this. Prints
 *
 *   glib-child-watch pidfd=<1 if a pidfd was open while GLib watched>
 *     sigchld=<default, or handled if GLib took SIGCHLD> status=<the
 *     child's exit status as the watch reported it>
 *
 * on one line, and exits with 0 once the watch reported the child, 2
 * where there is no GLib, 1 otherwise.
 */
#include <dirent.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

typedef void (*child_func)(int pid, int status, void *data);
typedef int (*source_func)(void *data);

static void *(*loop_new)(void *context, int running);
static void (*loop_run)(void *loop);
static void (*loop_quit)(void *loop);
static unsigned (*child_watch_add)(int pid, child_func func, void *data);
static unsigned (*timeout_add)(unsigned ms, source_func func, void *data);

static void *loop;
static int reported = -1;

static void on_child(int pid, int status, void *data) {
    (void)pid;
    (void)data;
    reported = status;
    loop_quit(loop);
}

static int on_timeout(void *data) {
    (void)data;
    loop_quit(loop);
    return 0;
}

/* Whether one of the program's descriptors is a pidfd. */
static int has_pidfd(void) {
    DIR *dir = opendir("/proc/self/fd");
    if (!dir) return 0;
    int found = 0;
    struct dirent *e;
    while ((e = readdir(dir))) {
        char path[300], target[64];
        snprintf(path, sizeof path, "/proc/self/fd/%s", e->d_name);
        ssize_t n = readlink(path, target, sizeof target - 1);
        if (n <= 0) continue;
        target[n] = 0;
        if (strcmp(target, "anon_inode:[pidfd]") == 0) found = 1;
    }
    closedir(dir);
    return found;
}

int main(void) {
    void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW);
    if (!glib) {
        printf("glib-child-watch no GLib\n");
        return 2;
    }
    loop_new = dlsym(glib, "g_main_loop_new");
    loop_run = dlsym(glib, "g_main_loop_run");
    loop_quit = dlsym(glib, "g_main_loop_quit");
    child_watch_add = dlsym(glib, "g_child_watch_add");
    timeout_add = dlsym(glib, "g_timeout_add");
    if (!loop_new || !loop_run || !loop_quit || !child_watch_add || !timeout_add) {
        printf("glib-child-watch GLib without its main loop\n");
        return 1;
    }

    /* A child that ends with 7 once it is told to. */
    int go[2];
    if (pipe(go) != 0) return 1;
    pid_t child = fork();
    if (child < 0) return 1;
    if (child == 0) {
        char byte;
        (void)read(go[0], &byte, 1);
        _exit(7);
    }

    loop = loop_new(NULL, 0);
    child_watch_add(child, on_child, NULL);
    int pidfd = has_pidfd();
    struct sigaction sa;
    sigaction(SIGCHLD, NULL, &sa);
    const char *sigchld = sa.sa_handler == SIG_DFL ? "default" : "handled";
    timeout_add(10000, on_timeout, NULL);
    (void)write(go[1], "x", 1);
    loop_run(loop);

    int status = reported >= 0 && WIFEXITED(reported) ? WEXITSTATUS(reported) : -1;
    printf("glib-child-watch pidfd=%d sigchld=%s status=%d\n", pidfd, sigchld, status);
    return status == 7 ? 0 : 1;
}
