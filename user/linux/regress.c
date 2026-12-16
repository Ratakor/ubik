#define _GNU_SOURCE
#include <errno.h>
#include <setjmp.h>
#include <signal.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "regress:%d: %s errno=%d\n", __LINE__, #x, errno); exit(1); } } while (0)
static volatile sig_atomic_t caught;
static volatile sig_atomic_t sender;
static sigjmp_buf escape;
static volatile sig_atomic_t resumed;
static void continued(int sig) { (void)sig; resumed = 1; }
static void handler(int sig, siginfo_t *info, void *context) {
    (void)context;
    if (sig == SIGUSR1) {
        caught++;
        sender = info->si_pid;
    }
    /* Force a different floating-point register image in the handler. */
    __asm__ volatile("pxor %%xmm15, %%xmm15" ::: "xmm15");
}
static void jumping(int sig) { (void)sig; siglongjmp(escape, 1); }
static int wait_for(pid_t child, int *status, int options) {
    int result;
    do { result = waitpid(child, status, options); } while (result < 0 && errno == EINTR);
    return result;
}
int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--spin") == 0) {
        CHECK(signal(SIGCONT, continued) != SIG_ERR);
        printf("UBIK LINUX foreground %s READY\n", argv[2]);
        fflush(stdout);
        for (;;) {
            if (resumed && tcgetpgrp(STDIN_FILENO) == getpgrp()) {
                resumed = 0;
                puts("UBIK LINUX foreground resumed READY");
                fflush(stdout);
            }
            __asm__ volatile("pause");
        }
    }
    struct sigaction action = { .sa_sigaction = handler, .sa_flags = SA_SIGINFO };
    CHECK(sigemptyset(&action.sa_mask) == 0);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    uint64_t before[2] __attribute__((aligned(16))) = {0x123456789abcdef0, 0xfedcba9876543210};
    uint64_t after[2] __attribute__((aligned(16)));
    __asm__ volatile("movdqa %0, %%xmm15" :: "m"(before) : "xmm15");
    CHECK(kill(getpid(), SIGUSR1) == 0);
    __asm__ volatile("movdqa %%xmm15, %0" : "=m"(after));
    CHECK(caught == 1 && sender == getpid() && memcmp(before, after, sizeof before) == 0);
    sigset_t blocked, pending;
    CHECK(sigemptyset(&blocked) == 0 && sigaddset(&blocked, SIGUSR1) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &blocked, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && kill(getpid(), SIGUSR1) == 0);
    CHECK(sigpending(&pending) == 0 && sigismember(&pending, SIGUSR1) == 1 && caught == 1);
    CHECK(sigprocmask(SIG_UNBLOCK, &blocked, NULL) == 0 && caught == 2);
    action.sa_handler = jumping;
    action.sa_flags = 0;
    CHECK(sigaction(SIGUSR2, &action, NULL) == 0);
    for (int i = 0; i < 20; i++) {
        if (sigsetjmp(escape, 1) == 0) {
            CHECK(kill(getpid(), SIGUSR2) == 0);
            CHECK(0);
        }
    }
    puts("UBIK LINUX signals PASS");
    int channel[2], status;
    CHECK(pipe(channel) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(channel[0]);
        CHECK(setpgid(0, 0) == 0);
        CHECK(getpgrp() == getpid());
        CHECK(write(channel[1], "!", 1) == 1);
        close(channel[1]);
        CHECK(kill(getpid(), SIGSTOP) == 0);
        _exit(23);
    }
    close(channel[1]);
    char byte;
    CHECK(read(channel[0], &byte, 1) == 1 && byte == '!');
    close(channel[0]);
    CHECK(wait_for(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(getpgid(child) == child);
    CHECK(kill(-child, SIGCONT) == 0);
    CHECK(wait_for(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 23);
    /* A userspace-only loop must receive signals at a timer return boundary. */
    child = fork();
    CHECK(child >= 0);
    if (!child) { for (;;) __asm__ volatile("pause"); }
    CHECK(kill(child, SIGKILL) == 0);
    CHECK(wait_for(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    puts("UBIK LINUX jobs PASS");
    CHECK(pipe(channel) == 0);
    close(channel[0]);
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(write(channel[1], "!", 1) == -1);
        _exit(99); /* Default SIGPIPE must terminate before write returns. */
    }
    close(channel[1]);
    CHECK(wait_for(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGPIPE);
    CHECK(signal(SIGPIPE, SIG_IGN) != SIG_ERR);
    CHECK(pipe(channel) == 0);
    close(channel[0]);
    CHECK(write(channel[1], "!", 1) == -1 && errno == EPIPE);
    close(channel[1]);
    CHECK(signal(SIGPIPE, SIG_DFL) != SIG_ERR);
    int ready[2];
    CHECK(pipe(channel) == 0 && pipe(ready) == 0);
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(channel[1]);
        close(ready[0]);
        CHECK(write(ready[1], "!", 1) == 1);
        close(ready[1]);
        CHECK(read(channel[0], &byte, 1) == -1);
        _exit(98);
    }
    close(channel[0]);
    close(ready[1]);
    CHECK(read(ready[0], &byte, 1) == 1);
    close(ready[0]);
    for (int i = 0; i < 16; i++) CHECK(sched_yield() == 0);
    CHECK(kill(child, SIGKILL) == 0);
    CHECK(wait_for(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    close(channel[1]);
    puts("UBIK LINUX pipe signals PASS");
    return 0;
}
