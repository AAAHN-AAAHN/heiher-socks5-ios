#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* Loaded into the test process on Linux. Without a variable it only checks;
 * bytes that a call reports as sent or received reach a real socket. */

static int
is_datagram (int fd)
{
    int type = 0;
    socklen_t length = sizeof (type);

    return !getsockopt (fd, SOL_SOCKET, SO_TYPE, &type, &length) &&
           type == SOCK_DGRAM;
}

static void
fail (const char *text)
{
    ssize_t res = write (STDERR_FILENO, text, strlen (text));

    (void)res;
    _exit (70);
}

/* The program has lost the processor on its way into the system. The file gets
 * the time at which the call really starts. */
static void
hold_up (void)
{
    const char *starts = getenv ("UDP_ECHO_LATE");
    struct timespec now;
    int fd;

    if (!starts)
        return;
    usleep (10000);
    fd = open (starts, O_WRONLY | O_APPEND);
    clock_gettime (CLOCK_MONOTONIC, &now);
    dprintf (fd, "%ld.%09ld\n", (long)now.tv_sec, now.tv_nsec);
    close (fd);
}

ssize_t
send (int fd, const void *data, size_t length, int flags)
{
    static __typeof__ (send) *next;
    static unsigned int calls[2];
    int datagram = is_datagram (fd);
    unsigned int call = ++calls[datagram];

    if (!next)
        next = dlsym (RTLD_NEXT, "send");
    if (datagram && getenv ("UDP_ECHO_DROP") && (call == 2 || call == 3)) {
        errno = EMSGSIZE;
        return -1;
    }
    if (getenv ("UDP_ECHO_FAULTS")) {
        if (call <= 2) {
            errno = call == 1 ? EINTR : EAGAIN;
            return -1;
        }
        if (!datagram && length > 3)
            length = 3;
    }
    hold_up ();

    return next (fd, data, length, flags);
}

ssize_t
recv (int fd, void *data, size_t length, int flags)
{
    static __typeof__ (recv) *next;
    static unsigned int calls[2];
    int datagram = is_datagram (fd);
    unsigned int call = ++calls[datagram];

    if (!next)
        next = dlsym (RTLD_NEXT, "recv");
    if (length > 2048)
        fail ("a receive buffer of more than 2,048 bytes\n");
    if (getenv ("UDP_ECHO_FAULTS")) {
        if (call == 1) {
            errno = datagram ? ECONNREFUSED : EINTR;
            return -1;
        }
        if (!datagram)
            length = 1;
    }

    return next (fd, data, length, flags);
}

int
connect (int fd, const struct sockaddr *address, socklen_t length)
{
    static __typeof__ (connect) *next;
    int res;

    if (!next)
        next = dlsym (RTLD_NEXT, "connect");
    hold_up ();
    res = next (fd, address, length);
    if (!res && getenv ("UDP_ECHO_FAULTS") && is_datagram (fd)) {
        errno = EINTR;
        return -1;
    }

    return res;
}

int
close (int fd)
{
    static __typeof__ (close) *next;
    int res;

    if (!next)
        next = dlsym (RTLD_NEXT, "close");
    res = next (fd);
    if (res < 0 && errno == EBADF)
        fail ("a descriptor was closed twice\n");

    return res;
}

int
getaddrinfo (const char *node, const char *service,
             const struct addrinfo *hints, struct addrinfo **res)
{
    static __typeof__ (getaddrinfo) *next;
    const char *lookups = getenv ("UDP_ECHO_LOOKUPS");

    if (!next)
        next = dlsym (RTLD_NEXT, "getaddrinfo");
    if (lookups) {
        int fd = open (lookups, O_WRONLY | O_APPEND);
        ssize_t written = write (fd, ".", 1);

        (void)written;
        flock (fd, LOCK_SH); /* The test decides how long a lookup takes. */
        close (fd);
    }

    return next (node, service, hints, res);
}
