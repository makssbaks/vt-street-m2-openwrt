#ifndef VT_SERIAL_H
#define VT_SERIAL_H

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef VT_T99_AT
#define VT_T99_AT "/dev/t99w175-at"
#endif
#ifndef VT_SYS_DEV_CHAR
#define VT_SYS_DEV_CHAR "/sys/dev/char"
#endif
#define VT_LOCK_FAILED (-2)

static long long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

/* All I/O, including lock contention, shares the caller's monotonic deadline. */
static int acquire_lock(long long deadline)
{
    /* Refuse redirected or shared lock objects in world-writable /tmp. */
    struct stat st;
    int fd = open(LOCK_FILE, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd < 0) return -1;
    if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() ||
        st.st_nlink != 1 || (st.st_mode & 0077)) {
        close(fd);
        errno = EACCES;
        return -1;
    }
    for (;;) {
        if (now_ms() >= deadline) { errno = ETIMEDOUT; break; }
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
        if (errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR) break;
        long long remain = deadline - now_ms();
        if (remain > 0) poll(NULL, 0, remain > 20 ? 20 : (int)remain);
    }
    int saved = errno;
    close(fd);
    errno = saved;
    return -1;
}

static int write_all(int fd, const void *buf, size_t len, long long deadline)
{
    const uint8_t *p = buf;
    while (len) {
        long long remain = deadline - now_ms();
        if (remain <= 0) { errno = ETIMEDOUT; return -1; }
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        int pr = poll(&pfd, 1, (int)remain);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) { if (!pr) errno = ETIMEDOUT; return -1; }
        if (!(pfd.revents & POLLOUT)) { errno = EIO; return -1; }
        ssize_t n = write(fd, p, len);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n <= 0) { if (!n) errno = EIO; return -1; }
        p += n;
        len -= (size_t)n;
    }
    return 0;
}

static int attribute_is(int dir, const char *path, const char *want)
{
    int fd = openat(dir, path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char data[16];
    ssize_t n = read(fd, data, sizeof(data));
    close(fd);
    if (n <= 0) return 0;
    if (data[n - 1] == '\n') n--;
    return (size_t)n == strlen(want) && !memcmp(data, want, (size_t)n);
}

/* Take a metadata-only snapshot before waiting for flock. Hold the sysfs
 * interface directory open so reusing a tty number cannot silently select
 * a replacement USB interface. This never opens the tty for I/O. */
struct t99_pin {
    struct stat tty;
    int dir;
    char path[sizeof(VT_SYS_DEV_CHAR) + 48];
};

static int pin_t99(struct t99_pin *pin)
{
    if (stat(VT_T99_AT, &pin->tty) || !S_ISCHR(pin->tty.st_mode)) return 0;
    int n = snprintf(pin->path, sizeof(pin->path), VT_SYS_DEV_CHAR "/%u:%u/device/..",
                     (unsigned)major(pin->tty.st_rdev), (unsigned)minor(pin->tty.st_rdev));
    if (n < 0 || (size_t)n >= sizeof(pin->path)) return 0;
    pin->dir = open(pin->path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    return pin->dir >= 0;
}

static int same_tty(const struct stat *a, const struct stat *b)
{
    return a->st_dev == b->st_dev && a->st_ino == b->st_ino && a->st_rdev == b->st_rdev;
}

static int t99_unchanged(const struct t99_pin *pin)
{
    struct stat alias, held, current;
    return !stat(VT_T99_AT, &alias) && same_tty(&pin->tty, &alias) &&
           !fstat(pin->dir, &held) && !stat(pin->path, &current) &&
           held.st_dev == current.st_dev && held.st_ino == current.st_ino;
}

/* Retain exclusive access for the entire transaction. Release it before
 * parsing the inbox or writing to a possibly blocked stdout/stderr. */
struct serial_state {
    int lockfd;
    struct termios saved;
};

/* Close the handoff window between the radio transaction and exec().
 * The identity is generated from local sysfs, never from a browser field. */
static int t99_generation_is(int dir, const char *expected)
{
    struct stat usb;
    char ino[32], num[4];
    const char *sep = strchr(expected, ':');
    if (!sep || sep == expected || (size_t)(sep-expected) >= sizeof(num) ||
        fstatat(dir, "..", &usb, 0)) return 0;
    for (const char *p = expected; p < sep; p++)
        if (*p < '0' || *p > '9') return 0;
    memcpy(num, expected, (size_t)(sep-expected));
    num[sep-expected] = '\0';
    int n = snprintf(ino, sizeof(ino), "%ju", (uintmax_t)usb.st_ino);
    return n > 0 && (size_t)n < sizeof(ino) && !strcmp(ino, sep+1) &&
           attribute_is(dir, "../devnum", num);
}

static int serial_open(const char *dev, struct serial_state *state, long long deadline,
                       const char *expected)
{
    struct termios tio;
    struct t99_pin pin = { .dir = -1 };
    int fd = -1;
    if (expected && strcmp(dev, VT_T99_AT)) { errno = ENODEV; return -1; }
    if (!strcmp(dev, VT_T99_AT) && !pin_t99(&pin)) { errno = ENODEV; return -1; }
    state->lockfd = acquire_lock(deadline);
    if (state->lockfd < 0) goto fail;

    if (pin.dir >= 0 && (!t99_unchanged(&pin) ||
        (expected && !t99_generation_is(pin.dir, expected)))) {
        errno = ENODEV;
        goto fail;
    }
    fd = open(dev, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) goto fail;
    if (pin.dir >= 0) {
        struct stat opened;
        if (fstat(fd, &opened) || !same_tty(&pin.tty, &opened) ||
            !attribute_is(pin.dir, "bInterfaceProtocol", "40") ||
            !attribute_is(pin.dir, "../idVendor", "05c6") ||
            !attribute_is(pin.dir, "../idProduct", "9025") || !t99_unchanged(&pin)) {
            errno = ENODEV;
            goto fail;
        }
        close(pin.dir);
        pin.dir = -1;
    }
    if (tcgetattr(fd, &state->saved) < 0) goto fail;
    tio = state->saved;
    cfmakeraw(&tio);
    cfsetispeed(&tio, B115200);
    cfsetospeed(&tio, B115200);
    tio.c_cflag |= CLOCAL | CREAD;
#ifdef CRTSCTS
    tio.c_cflag &= ~CRTSCTS;
#endif
    tio.c_cc[VMIN] = 0;
    tio.c_cc[VTIME] = 0;
    if (tcsetattr(fd, TCSANOW, &tio) < 0) goto fail;
    if (tcflush(fd, TCIOFLUSH) < 0) {
        int saved = errno;
        (void)tcsetattr(fd, TCSANOW, &state->saved);
        errno = saved;
        goto fail;
    }
    return fd;
fail:
    {
        int saved = errno;
        if (fd >= 0) close(fd);
        if (pin.dir >= 0) close(pin.dir);
        if (state->lockfd >= 0) close(state->lockfd);
        errno = saved;
        return state->lockfd < 0 ? VT_LOCK_FAILED : -1;
    }
}

static void serial_close(int fd, const struct serial_state *state)
{
    (void)tcsetattr(fd, TCSANOW, &state->saved);
    close(fd);
    close(state->lockfd);
}

#endif
