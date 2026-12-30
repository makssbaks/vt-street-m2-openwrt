#define _DEFAULT_SOURCE
#include <stdlib.h>

#define DEFAULT_DEV "/dev/ttyACM0"
#define DEFAULT_TIMEOUT_MS 1500
#define MAX_TIMEOUT_MS 120000
#define BUF_SIZE 8192
#ifndef LOCK_FILE
#define LOCK_FILE "/tmp/vtmodem-at.lock"
#endif

#include "vt-serial.h"

/* Scan each received byte once. Stop at the first complete result line:
 * trailing unsolicited notifications must not become command payload. */
static int buffer_final(char *buf, size_t previous, size_t len, size_t *start)
{
    for (size_t i = previous; i < len; i++) {
        if (!buf[i]) { errno = EPROTO; return -1; }
        if (buf[i] != '\r' && buf[i] != '\n') continue;
        size_t n = i - *start;
        const char *line = buf + *start;
        *start = i + 1;
        if (n == 2 && !memcmp(line, "OK", 2)) {
            buf[i] = 0;
            return 1;
        }
        if ((n == 5 && !memcmp(line, "ERROR", 5)) ||
            (n >= 11 && (!memcmp(line, "+CME ERROR:", 11) ||
                         !memcmp(line, "+CMS ERROR:", 11)))) {
            buf[i] = 0;
            return 2;
        }
    }
    return 0;
}

static int transact(int fd, const char *cmd, char *out, size_t outsz,
                    long long deadline)
{
    char tx[512];
    size_t used = 0, start = 0;
    out[0] = 0;
    int n = snprintf(tx, sizeof(tx), "%s\r", cmd);
    if (n <= 0 || (size_t)n >= sizeof(tx)) { errno = EINVAL; return 1; }
    if (write_all(fd, tx, (size_t)n, deadline) < 0)
        return errno == ETIMEDOUT ? 3 : 1;

    while (used + 1 < outsz) {
        long long remain = deadline - now_ms();
        if (remain <= 0) return 3;
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        int pr = poll(&pfd, 1, (int)remain);
        if (pr < 0 && errno == EINTR) continue;
        if (pr < 0) return 1;
        if (!pr) return 3;
        if (!(pfd.revents & POLLIN)) { errno = EIO; return 1; }
        ssize_t r = read(fd, out + used, outsz - used - 1);
        if (r < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (r <= 0) { errno = EIO; return 1; }
        int final = buffer_final(out, used, used + (size_t)r, &start);
        if (final < 0) return 1;
        used += (size_t)r;
        if (final) return final == 1 ? 0 : 2;
    }
    errno = EMSGSIZE;
    return 4;
}

static void print_payload(char *buf, const char *cmd)
{
    char *save = NULL;
    for (char *line = strtok_r(buf, "\r\n", &save); line; line = strtok_r(NULL, "\r\n", &save))
        if (strcmp(line, "OK") && strcmp(line, cmd) && strcmp(line, "ATE0"))
            puts(line);
}

static void usage(const char *prog)
{
    fprintf(stderr,
            "usage: %s [-t timeout_ms] [-g devnum:inode] [device] 'AT+COMMAND'\n",
            prog);
}

int main(int argc, char **argv)
{
    const char *dev = DEFAULT_DEV;
    const char *cmd, *expected = NULL;
    struct serial_state serial;
    char buf[BUF_SIZE];
    int fd, rc;
    int timeout_ms = DEFAULT_TIMEOUT_MS;
    int argi = 1;

    if (argi < argc && !strcmp(argv[argi], "-t")) {
        char *end = NULL;
        long v;

        if (argi + 1 >= argc) {
            usage(argv[0]);
            return 64;
        }

        errno = 0;
        v = strtol(argv[argi + 1], &end, 10);
        if (errno || !end || *end || v < 100 || v > MAX_TIMEOUT_MS) {
            fprintf(stderr, "invalid timeout_ms (100-%d)\n", MAX_TIMEOUT_MS);
            return 64;
        }
        timeout_ms = (int)v;
        argi += 2;
    }

    if (argi < argc && !strcmp(argv[argi], "-g")) {
        if (argc - argi != 4) { usage(argv[0]); return 64; }
        expected = argv[argi + 1];
        argi += 2;
    }
    if (argc - argi == 1) {
        cmd = argv[argi];
    } else if (argc - argi == 2) {
        dev = argv[argi];
        cmd = argv[argi + 1];
    } else {
        usage(argv[0]);
        return 64;
    }

    if (strncmp(cmd, "AT", 2) || strlen(cmd) > 510) {
        fprintf(stderr, "command must begin with AT and fit in 510 bytes\n");
        return 64;
    }

    for (const unsigned char *p = (const unsigned char *)cmd; *p; p++) {
        if (*p < 0x20 || *p == 0x7f) {
            fprintf(stderr, "control character in command\n");
            return 64;
        }
    }
    long long deadline = now_ms() + timeout_ms;
    fd = serial_open(dev, &serial, deadline, expected);
    if (fd < 0) {
        int timed_out = errno == ETIMEDOUT;
        perror(fd == VT_LOCK_FAILED ? "modem lock" : dev);
        return timed_out ? 3 : 1;
    }

    /* Echo is filtered below; avoid a separate configuration transaction. */
    rc = transact(fd, cmd, buf, sizeof(buf), deadline);
    int saved = errno;
    serial_close(fd, &serial);
    errno = saved;
    if (rc == 1) perror("AT transaction");
    else if (rc == 3) fprintf(stderr, "AT timeout without final result\n");
    else if (rc == 4) fprintf(stderr, "AT response too large\n");
    else print_payload(buf, cmd);
    return rc;
}
