// PTY fixture only. No shell, shell expansion or interpreter. The output
// scene uses a separate FIFO so its trigger cannot wake the terminal reader.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int next(int fd) {
    unsigned char byte;
    ssize_t n;
    do { n = read(fd, &byte, 1); } while (n < 0 && errno == EINTR);
    return n == 1 ? byte : -1;
}

static int logs(void) {
    for (unsigned int i = 0; i < 1000000; i++) {
        for (int j = 0; j < 8; j++) {
            if (printf("BG%08u 0123456789 ABCDEF\033[32m build\033[0m\r\n", i * 8 + j) < 0) return 1;
        }
        if (fflush(stdout)) return 1;
        usleep(8000);
    }
    return 0;
}

// Keep all eight PTYs at the same line number without sending input
// through the connection being measured.
static int bursts(int fd) {
    int pane = next(STDIN_FILENO);
    if (pane < '0' || pane > '7') return 1;
    for (unsigned int i = 0; i < 10000; i++) {
        if (next(fd) != '.') return 0;
        char buf[1024];
        size_t length = 0;
        for (int j = 0; j < 16; j++) {
            int n = snprintf(buf + length, sizeof buf - length,
                             "B%c%08u 0123456789 ABCDEF\033[32m build\033[0m\r\n", pane, i * 16 + j);
            if (n < 0 || (size_t)n >= sizeof buf - length) return 1;
            length += (size_t)n;
        }
        for (size_t done = 0; done < length;) {
            ssize_t written = write(STDOUT_FILENO, buf + done, length - done);
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) return 1;
            done += (size_t)written;
        }
    }
    return 0;
}

int main(void) {
    struct termios tty;
    if (tcgetattr(STDIN_FILENO, &tty)) return 1;
    cfmakeraw(&tty);
    if (tcsetattr(STDIN_FILENO, TCSANOW, &tty)) return 1;
    if (printf("\033[2J\033[H\033[?25lWS_READY") < 0 || fflush(stdout)) return 1;
    int role = next(STDIN_FILENO);
    if (role == 'b') return logs();
    if (role != 'o' && role != 'i' && role != 't') return 1;
    int fd = STDIN_FILENO;
    if (role == 'o' || role == 't') {
        fd = open("ticks", O_RDONLY | O_NOFOLLOW);
        struct stat st;
        if (fd < 0 || fstat(fd, &st) || !S_ISFIFO(st.st_mode)) return 1;
    }
    if (printf("\033[H\033[2KWS_ARMED") < 0 || fflush(stdout)) return 1;
    if (role == 't') return bursts(fd);
    for (unsigned int i = 1; i <= 128; i++) {
        int c = next(fd);
        if (c < 0) break;
        if (c != '\r' && c != '\n') return 1;
        unsigned long long ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (printf("\033[H\033[2KWS%03u:%020llu!", i, ns) < 0 || fflush(stdout)) return 1;
    }
    return 0;
}
