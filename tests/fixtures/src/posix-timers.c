/* POSIX timers as programs use them, through the C library's own
 * timer_create: SIGEV_SIGNAL with a handler (si_code SI_TIMER, the
 * value given, timer_getoverrun), and SIGEV_THREAD, which glibc and musl
 * both do in user space: a helper thread that waits for the timer's
 * signal (SIGEV_THREAD_ID to it, a real-time signal the library keeps
 * for itself) and calls the function. Built against glibc (dynamic) and
 * musl (static).
 *
 *   posix-timers
 *
 * Exits with 0 if all is as it should be, otherwise with the number of
 * the first check that failed (and says which).
 */
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static int check_no;

static void expect(int ok, const char *what) {
    check_no++;
    if (!ok) {
        printf("posix-timers: check %d failed: %s\n", check_no, what);
        fflush(stdout);
        _exit(check_no);
    }
}

static long long now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

static volatile sig_atomic_t signals;
static volatile int last_code, last_value, last_overrun;

static void on_signal(int sig, siginfo_t *info, void *ctx) {
    (void)sig;
    (void)ctx;
    last_code = info->si_code;
    last_value = info->si_value.sival_int;
    last_overrun = info->si_overrun;
    signals++;
}

static atomic_int calls;
static atomic_int wrong_value;
static pthread_t first_thread;
static atomic_int thread_seen;

static void on_expiry(union sigval v) {
    if (v.sival_int != 4242) atomic_fetch_add(&wrong_value, 1);
    /* Run in a thread of the library's, not this program's main one. */
    if (!pthread_equal(pthread_self(), first_thread)) atomic_store(&thread_seen, 1);
    atomic_fetch_add(&calls, 1);
}

static void wait_for(atomic_int *n, int want, long long ms) {
    long long until = now_ns() + ms * 1000000LL;
    while (atomic_load(n) < want && now_ns() < until) {
        struct timespec ts = {0, 1000000};
        nanosleep(&ts, NULL);
    }
}

int main(void) {
    first_thread = pthread_self();

    /* SIGEV_SIGNAL, a handler with siginfo. */
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_signal;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    expect(sigaction(SIGRTMIN + 4, &sa, NULL) == 0, "sigaction");
    struct sigevent sev;
    memset(&sev, 0, sizeof sev);
    sev.sigev_notify = SIGEV_SIGNAL;
    sev.sigev_signo = SIGRTMIN + 4;
    sev.sigev_value.sival_int = 77;
    timer_t t;
    expect(timer_create(CLOCK_MONOTONIC, &sev, &t) == 0, "timer_create SIGEV_SIGNAL");
    struct itimerspec spec = {{0, 5000000}, {0, 5000000}};
    long long start = now_ns();
    expect(timer_settime(t, 0, &spec, NULL) == 0, "timer_settime");
    while (signals < 5 && now_ns() - start < 5000000000LL) pause();
    expect(signals >= 5, "five signals of a timer every 5 ms");
    expect(now_ns() - start >= 5 * 5000000LL - 5000000LL, "not before their time");
    expect(last_code == SI_TIMER && last_value == 77, "si_code SI_TIMER and the value given");
    expect(last_overrun >= 0 && timer_getoverrun(t) >= 0, "overruns");
    struct itimerspec cur;
    expect(timer_gettime(t, &cur) == 0 && cur.it_interval.tv_nsec == 5000000, "timer_gettime");
    expect(timer_delete(t) == 0, "timer_delete");
    expect(timer_gettime(t, &cur) == -1 && errno == EINVAL, "gone once deleted");

    /* SIGEV_THREAD: one shot, then every 10 ms. */
    memset(&sev, 0, sizeof sev);
    sev.sigev_notify = SIGEV_THREAD;
    sev.sigev_notify_function = on_expiry;
    sev.sigev_value.sival_int = 4242;
    expect(timer_create(CLOCK_REALTIME, &sev, &t) == 0, "timer_create SIGEV_THREAD");
    struct itimerspec once = {{0, 0}, {0, 20000000}};
    expect(timer_settime(t, 0, &once, NULL) == 0, "timer_settime once");
    wait_for(&calls, 1, 5000);
    expect(atomic_load(&calls) == 1, "the function called once");
    struct itimerspec every = {{0, 10000000}, {0, 10000000}};
    expect(timer_settime(t, 0, &every, NULL) == 0, "timer_settime every 10 ms");
    wait_for(&calls, 6, 5000);
    expect(atomic_load(&calls) >= 6, "called again and again");
    expect(timer_delete(t) == 0, "timer_delete SIGEV_THREAD");
    int after = atomic_load(&calls);
    struct timespec pause_ts = {0, 50000000};
    nanosleep(&pause_ts, NULL);
    /* At most one call that was under way as it was deleted. */
    expect(atomic_load(&calls) <= after + 1, "no calls once deleted");
    expect(atomic_load(&wrong_value) == 0, "the value given");
    expect(atomic_load(&thread_seen) == 1, "called in another thread");

    /* A second SIGEV_THREAD timer, deleted before it expires. */
    expect(timer_create(CLOCK_MONOTONIC, &sev, &t) == 0, "timer_create again");
    struct itimerspec later = {{0, 0}, {1, 0}};
    expect(timer_settime(t, 0, &later, NULL) == 0, "timer_settime later");
    int before = atomic_load(&calls);
    expect(timer_delete(t) == 0, "timer_delete before it expires");
    nanosleep(&pause_ts, NULL);
    expect(atomic_load(&calls) == before, "nothing from a deleted timer");

    printf("posix-timers: ok\n");
    return 0;
}
