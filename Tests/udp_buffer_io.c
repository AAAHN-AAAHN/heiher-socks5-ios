/*
 * Receiving datagrams of every size from real sockets. On Linux the test is also
 * built with the code of Darwin (PLATFORM_PATHS=1) and of the other systems
 * (PLATFORM_PATHS=2), FIONREAD then answers SO_NREAD.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <netinet/in.h>
#include <netinet/udp.h>
#include <sys/ioctl.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-memory-allocator.h>

#if defined(PLATFORM_PATHS)
#undef __linux__
#if PLATFORM_PATHS == 1
#define __APPLE__ 1
#define SO_NREAD 0x1020
#endif
#endif

/* Systems that cannot tell the size of a datagram make room for the largest. */
#if defined(PLATFORM_PATHS) && PLATFORM_PATHS == 2
#define UNKNOWN_SIZE 1
#else
#define UNKNOWN_SIZE 0
#endif

static int fail_allocation, fail_receive, small_hint, cut_error, peeks;

static void *
test_malloc (size_t size)
{
    if (fail_allocation)
        return NULL;
    return malloc (size);
}

static ssize_t
test_recv (int fd, void *buf, size_t len, int flags, HevTaskIOYielder yielder,
           void *data)
{
    if (flags & MSG_PEEK) {
        peeks++;
        /* A larger datagram arrives after an empty queue was seen. */
        if (small_hint)
            return 1;
        /* Windows reports a datagram that does not fit as an error. */
        if (cut_error && hev_task_io_socket_recv (fd, buf, len, flags, yielder,
                                                  data) == (ssize_t)len) {
            errno = EMSGSIZE;
            return -1;
        }
    }
    return hev_task_io_socket_recv (fd, buf, len, flags, yielder, data);
}

static ssize_t
test_recvmsg (int fd, struct msghdr *mh, int flags, HevTaskIOYielder yielder,
              void *data)
{
    if (fail_receive) {
        fail_receive--;
        errno = ECONNREFUSED;
        return -1;
    }
    return hev_task_io_socket_recvmsg (fd, mh, flags, yielder, data);
}

#if defined(PLATFORM_PATHS) && PLATFORM_PATHS == 1
static int
test_getsockopt (int fd, int level, int name, void *value, socklen_t *len)
{
    if (name == SO_NREAD)
        return ioctl (fd, FIONREAD, value);
    return getsockopt (fd, level, name, value, len);
}
#define getsockopt test_getsockopt
#endif

#define hev_malloc test_malloc
#define hev_realloc realloc
#define hev_free free
#define hev_task_io_socket_recv test_recv
#define hev_task_io_socket_recvmsg test_recvmsg
#include "hev-socks5-udp.c"
#undef hev_task_io_socket_recv
#undef hev_task_io_socket_recvmsg
#undef getsockopt

#define NUM 4

static HevSocks5 self = { .type = HEV_SOCKS5_TYPE_UDP_IN_TCP, .timeout = 1000 };
static HevSocks5UDPBuffer buffer;
static unsigned char bytes[65507];
static struct mmsghdr vec[NUM];
static struct iovec iov[NUM];
static unsigned char base[NUM][UDP_BUF_SIZE];
static struct sockaddr_in6 names[NUM];
static int in, out, mark;

static int
receive (void)
{
    int i;

    for (i = 0; i < NUM; i++) {
        iov[i].iov_base = base[i];
        iov[i].iov_len = UDP_BUF_SIZE;
        vec[i].msg_hdr = (struct msghdr){ .msg_iov = &iov[i],
                                          .msg_iovlen = 1,
                                          .msg_name = &names[i],
                                          .msg_namelen = sizeof (names[i]) };
    }

    return udp_recvmmsg ((HevSocks5UDP *)&self, in, vec, NUM, MSG_DONTWAIT,
                         &buffer);
}

/* Darwin delivers with a delay but in order, so the mark arrives behind it. */
static void
submit (unsigned int size)
{
    struct pollfd event = { .fd = mark, .events = POLLIN };
    char byte;

    assert (send (out, bytes, size, 0) == size);
    assert (send (mark, "x", 1, 0) == 1);
    assert (poll (&event, 1, 2000) == 1 && recv (mark, &byte, 1, 0) == 1);
}

static void
expect (int i, unsigned int size)
{
    assert (vec[i].msg_len == size);
    assert (!(vec[i].msg_hdr.msg_flags & MSG_TRUNC));
    assert (!memcmp (iov[i].iov_base, bytes, size));
    assert ((size > UDP_BUF_SIZE - UNKNOWN_SIZE) ==
            (iov[i].iov_base != base[i]));
}

static void
expect_steps (unsigned int size)
{
    if (UNKNOWN_SIZE)
        size = UINT16_MAX;
    assert (buffer.steps == (size + 499) / 500 - 3);
}

/* The recorded need is the size that arrived, not the room for it. */
static void
expect_need (unsigned int size)
{
    unsigned int now = hev_socks5_udp_time_ms ();
    unsigned int steps = buffer.steps;

    while (steps &&
           now - buffer.need_ts[steps - 1] >= UDP_BUFFER_HOLD_SECONDS * 1000)
        steps--;
    assert (steps == (size + 499) / 500 - 3);
}

static void
release (void)
{
    if (buffer.steps)
        free (buffer.need_ts);
    buffer.steps = 0;
}

static int
loopback (int family, struct sockaddr_storage *addr, socklen_t *len)
{
    int space = 512 * 1024;
    int fd;

    fd = socket (family, SOCK_DGRAM, 0);
    assert (fd >= 0);
    assert (!setsockopt (fd, SOL_SOCKET, SO_SNDBUF, &space, sizeof (space)));
    assert (!setsockopt (fd, SOL_SOCKET, SO_RCVBUF, &space, sizeof (space)));
    memset (addr, 0, sizeof (*addr));
    addr->ss_family = family;
    if (family == AF_INET) {
        struct sockaddr_in *sa = (struct sockaddr_in *)addr;

        sa->sin_addr.s_addr = htonl (INADDR_LOOPBACK);
        *len = sizeof (*sa);
    } else {
        ((struct sockaddr_in6 *)addr)->sin6_addr = in6addr_loopback;
        *len = sizeof (struct sockaddr_in6);
    }
    assert (!bind (fd, (struct sockaddr *)addr, *len));
    assert (!getsockname (fd, (struct sockaddr *)addr, len));
    assert (!fcntl (fd, F_SETFL, O_NONBLOCK));

    return fd;
}

static void
sizes (int family)
{
    static const unsigned int each[] = { 0,    1,     1499,  1500,  1501,
                                         2000, 2001,  4096,  30001, 48001,
                                         1500, 65000, 65507, 7 };
    struct sockaddr_storage addr;
    socklen_t len;
    size_t i;

    in = loopback (family, &addr, &len);
    out = socket (family, SOCK_DGRAM, 0);
    i = 256 * 1024;
    assert (!setsockopt (out, SOL_SOCKET, SO_SNDBUF, &i, sizeof (int)));
    assert (!connect (out, (struct sockaddr *)&addr, len));

    assert (receive () == -1 && errno == EAGAIN);
    for (i = 0; i < sizeof (each) / sizeof (each[0]); i++) {
        submit (each[i]);
        assert (receive () == 1);
        expect (0, each[i]);
    }
    expect_steps (65507);
    release ();

    /* Mixed queue: order and boundaries stay, a batch holds one large one. */
    submit (0);
    submit (2048);
    submit (7);
    submit (48001);
    submit (1200);
    assert (receive () == 3);
    expect (0, 0);
    expect (1, 2048);
    expect (2, 7);
    expect_steps (2048);
    expect_need (2048);
    assert (receive () == 2);
    expect (0, 48001);
    expect (1, 1200);
    expect_steps (48001);
    release ();

    /* A datagram of 1500 bytes also occupies the block if its size is unknown. */
    submit (1500);
    submit (2048);
    assert (receive () == 2 - UNKNOWN_SIZE);
    expect (0, 1500);
    if (UNKNOWN_SIZE)
        assert (receive () == 1);
    expect (1 - UNKNOWN_SIZE, 2048);
    release ();

    /* No memory: that datagram is cut and marked, the next one is intact. */
    fail_allocation = 1;
    submit (2048);
    submit (9);
    assert (receive () == 2);
    assert (vec[0].msg_hdr.msg_flags & MSG_TRUNC);
    expect (1, 9);
    assert (!buffer.steps);
    fail_allocation = 0;

    /* A cut datagram is no need for more capacity. */
    submit (2048);
    small_hint = 1;
    peeks = 0;
    assert (receive () == 1);
    small_hint = 0;
    assert (peeks == 2 && (vec[0].msg_hdr.msg_flags & MSG_TRUNC));
    assert (!buffer.steps);

    close (in);
    close (out);
}

/* Errors of sent datagrams stay behind or in front of the received ones. */
static void
errors (void)
{
    struct sockaddr_storage local, addr;
    socklen_t len;
    int i;

    in = loopback (AF_INET, &local, &len);
    out = loopback (AF_INET, &addr, &len);
    assert (!connect (in, (struct sockaddr *)&addr, len));
    assert (!connect (out, (struct sockaddr *)&local, len));

    /* An error between both calls loses neither the datagram nor the slot. */
    submit (2100);
    fail_receive = 1;
    assert (receive () == 1);
    expect (0, 2100);
    submit (2100);
    fail_receive = NUM + 1;
    assert (receive () == -1 && errno == ECONNREFUSED && !fail_receive);
    for (i = 0; i < NUM; i++)
        assert (iov[i].iov_base == base[i] && iov[i].iov_len == UDP_BUF_SIZE);
    assert (receive () == 1);
    expect (0, 2100);

    submit (21);
    submit (2100);
    close (out);
    assert (send (in, "x", 1, 0) == 1);
    usleep (20000);
    for (i = 0; i < 2;) {
        int res = receive ();

        assert (res > 0);
        expect (0, i ? 2100 : 21);
        if (res > 1)
            expect (1, 2100);
        i += res;
    }
    assert (receive () == -1 && errno == EAGAIN);
    release ();
    close (in);

    /* An error that stays is reported after a limited number of tries. */
    in = -1;
    peeks = 0;
    assert (receive () == -1 && errno == EBADF);
    assert (peeks == NUM + 1);
}

/* Without a buffer the public functions read a whole batch with one call. */
static void
plain (void)
{
    struct sockaddr_storage addr;
    socklen_t len;

    in = loopback (AF_INET, &addr, &len);
    out = loopback (AF_INET, &(struct sockaddr_storage){ 0 }, &len);
    assert (!connect (out, (struct sockaddr *)&addr, len));
    submit (7);
    receive ();
    submit (7);
    submit (2048);
    peeks = 0;
    assert (udp_recvmmsg ((HevSocks5UDP *)&self, in, vec, NUM, MSG_DONTWAIT,
                          NULL) >= 1);
    assert (!peeks);
    close (in);
    close (out);
}

static void
control (void)
{
    HevSocks5 udp = { .type = HEV_SOCKS5_TYPE_UDP_IN_UDP, .timeout = 1000 };
    int fds[2];
    char byte;

    assert (!socketpair (AF_UNIX, SOCK_STREAM, 0, fds));
    assert (!fcntl (fds[0], F_SETFL, O_NONBLOCK));
    udp.fd = fds[0];
    assert (!udp_check_ctrl (&udp) && udp.timeout == 1000);
    assert (send (fds[1], "x", 1, 0) == 1);
    assert (!udp_check_ctrl (&udp) && udp.timeout == 1000);
    assert (recv (fds[0], &byte, 1, 0) == -1 && errno == EAGAIN);
    assert (!shutdown (fds[1], SHUT_WR));
    assert (udp_check_ctrl (&udp) == -1 && !udp.timeout);
    close (fds[0]);
    close (fds[1]);
}

int
main (void)
{
    struct sockaddr_storage addr;
    socklen_t len;
    size_t i;

    for (i = 0; i < sizeof (bytes); i++)
        bytes[i] = i % 251;
    mark = loopback (AF_INET, &addr, &len);
    assert (!connect (mark, (struct sockaddr *)&addr, len));

    sizes (AF_INET);
    puts ("PASS: IPv4 sizes 0 to 65507, mixed queue, no memory, late growth");
    sizes (AF_INET6);
    puts ("PASS: the same with IPv6");
    if (UNKNOWN_SIZE) {
        cut_error = 1;
        sizes (AF_INET);
        cut_error = 0;
        puts ("PASS: the same if a cut datagram is an error");
    }
    errors ();
    puts ("PASS: pending errors hide no datagram, lasting errors end");
    plain ();
    control ();
    puts ("PASS: public receive path and control connection");

    return 0;
}
