// Benchmarks-only synthetic PTY child. No shell execution, files or telemetry.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int getb(void) {
    unsigned char c;
    ssize_t n;
    do { n = read(STDIN_FILENO, &c, 1); } while (n < 0 && errno == EINTR);
    if (n == 1) return (int)c;
    return n == 0 ? -1 : -2;
}

static int wait_until(uint64_t target) {
    for (;;) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now == 0) return -1;
        if (now >= target) return 0;
        uint64_t rem = target - now;
        struct timespec ts = {
            .tv_sec = (time_t)(rem / 1000000000ULL),
            .tv_nsec = (long)(rem % 1000000000ULL)
        };
        if (nanosleep(&ts, NULL) == 0) continue;
        if (errno != EINTR) return -1;
    }
}

int main(void) {
    struct termios tty;
    if (tcgetattr(STDIN_FILENO, &tty) != 0) return 1;
    cfmakeraw(&tty);
    if (tcsetattr(STDIN_FILENO, TCSANOW, &tty) != 0) return 1;
    if (fputs("\033[2J\033[H\033[?25lWS_READY\r\n", stdout) == EOF ||
        fflush(stdout) != 0) return 1;

    if (getb() != 'r') return 1;
    unsigned int total = 0;
    for (int i = 0; i < 3; i++) {
        int c = getb();
        if (c < '0' || c > '9') return 1;
        total = total * 10u + (unsigned int)(c - '0');
    }
    if (total < 12u || total > 140u) return 1;

    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (start == 0) return 1;
    unsigned long long rows = 0;
    unsigned int ticks = total * 10u;
    for (unsigned int t = 1; t <= ticks; t++) {
        uint64_t due = start + (uint64_t)t * 100000000ULL;
        if (wait_until(due)) return 1;
        for (int j = 0; j < 8; j++) {
            rows++;
            if (printf("BG%06llu build \033[32mok\033[0m\r\n", rows) < 0) return 1;
        }
        // A late producer must not silently catch up in a burst.
        if (fflush(stdout) != 0 || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= due + 100000000ULL) return 1;
    }
    if (printf("WS_DONE:%06llu!\r\n", rows) < 0 || fflush(stdout) != 0) return 1;

    return getb() == -2 ? 1 : 0;
}
