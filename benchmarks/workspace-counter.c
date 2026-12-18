// Benchmarks-only synthetic PTY child. No shell execution, files or telemetry.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

// Keep the cause available even if the PTY cannot deliver a final line.
enum failure {
    TTY_SETUP = 20, READY_WRITE, BAD_TRIGGER, BAD_DURATION, CLOCK_FAILED,
    SLEEP_FAILED, BATCH_WRITE, LATE_WAKE, LATE_FINISH, DONE_WRITE, STOP_READ
};

static int getb(void) {
    unsigned char c;
    ssize_t n;
    do { n = read(STDIN_FILENO, &c, 1); } while (n < 0 && errno == EINTR);
    if (n == 1) return (int)c;
    return n == 0 ? -1 : -2;
}

static int wait_until(uint64_t target, uint64_t *wake) {
    for (;;) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now == 0) return CLOCK_FAILED;
        if (now >= target) {
            *wake = now;
            return 0;
        }
        uint64_t rem = target - now;
        struct timespec ts = {
            .tv_sec = (time_t)(rem / 1000000000ULL),
            .tv_nsec = (long)(rem % 1000000000ULL)
        };
        if (nanosleep(&ts, NULL) == 0) continue;
        if (errno != EINTR) return SLEEP_FAILED;
    }
}

int main(void) {
    struct termios tty;
    if (tcgetattr(STDIN_FILENO, &tty) != 0) return TTY_SETUP;
    cfmakeraw(&tty);
    if (tcsetattr(STDIN_FILENO, TCSANOW, &tty) != 0) return TTY_SETUP;
    if (fputs("\033[2J\033[H\033[?25lWS_READY\r\n", stdout) == EOF ||
        fflush(stdout) != 0) return READY_WRITE;

    if (getb() != 'r') return BAD_TRIGGER;
    unsigned int total = 0;
    for (int i = 0; i < 3; i++) {
        int c = getb();
        if (c < '0' || c > '9') return BAD_DURATION;
        total = total * 10u + (unsigned int)(c - '0');
    }
    if (total < 12u || total > 140u) return BAD_DURATION;

    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (start == 0) return CLOCK_FAILED;
    unsigned long long rows = 0;
    unsigned int ticks = total * 10u;
    for (unsigned int t = 1; t <= ticks; t++) {
        uint64_t due = start + (uint64_t)t * 100000000ULL;
        uint64_t wake = 0;
        int error = wait_until(due, &wake);
        if (error) return error;
        for (int j = 0; j < 8; j++) {
            rows++;
            if (printf("BG%06llu build \033[32mok\033[0m\r\n", rows) < 0) return BATCH_WRITE;
        }
        // A late producer must not silently catch up in a burst.
        if (fflush(stdout) != 0) return BATCH_WRITE;
        uint64_t finish = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (finish < wake) return CLOCK_FAILED;
        if (finish >= due + 100000000ULL) {
            // Report offsets only on a failed run. A late finish includes
            // scheduling and formatting time as well as the write itself.
            fprintf(stderr, "WS_LATE %u %llu %llu\r\n", t,
                    (unsigned long long)(wake - due), (unsigned long long)(finish - due));
            return wake >= due + 100000000ULL ? LATE_WAKE : LATE_FINISH;
        }
    }
    if (printf("WS_DONE:%06llu!\r\n", rows) < 0 || fflush(stdout) != 0) return DONE_WRITE;

    return getb() == '!' ? 0 : STOP_READ;
}
