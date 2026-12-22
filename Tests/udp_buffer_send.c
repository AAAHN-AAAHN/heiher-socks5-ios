/*
 * The single datagram send function with scripted system calls. Linux also runs
 * the code of Darwin, which rejects datagrams above the size of the send buffer.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <netinet/udp.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-memory-allocator.h>

#if defined(PLATFORM_PATHS) && PLATFORM_PATHS == 1
#undef __linux__
#define __APPLE__ 1
#define SO_NREAD 0x1020
#endif

static int script[4], sends, options, space, refuse;
static struct mmsghdr *expected;

static int
test_sendmmsg (int fd, void *vec, unsigned int num, int flags,
               HevTaskIOYielder yielder, void *data)
{
    int res = script[sends++];

    assert (fd == 19 && vec == expected && num == 2);
    assert (flags == MSG_WAITALL && yielder && data);
    /* The yielder of a cancelled send may leave any error behind. */
    errno = res == -2 ? EMSGSIZE : -res;

    return res < 0 ? (res == -2 ? -2 : -1) : res;
}

static int
test_setsockopt (int fd, int level, int name, const void *value, socklen_t len)
{
    assert (fd == 19 && level == SOL_SOCKET && name == SO_SNDBUF);
    assert (len == sizeof (int));
    options++;
    space = *(const int *)value;

    return refuse ? -1 : 0;
}

#define hev_task_io_socket_sendmmsg test_sendmmsg
#define hev_task_io_socket_setsockopt test_setsockopt
#include "hev-socks5-udp.c"

static int
run (int first, int second)
{
    HevSocks5 self = { .timeout = 1000 };
    struct iovec iov[] = { { "", 3 }, { "", 7 }, { "", 48001 }, { "", 5 } };
    struct mmsghdr vec[2] = {
        { .msg_hdr = { .msg_iov = iov, .msg_iovlen = 3 } },
        { .msg_hdr = { .msg_iov = &iov[3], .msg_iovlen = 1 } },
    };

    expected = vec;
    script[0] = first;
    script[1] = second;
    sends = options = space = 0;

    return udp_sendmmsg ((HevSocks5UDP *)&self, 19, vec, 2);
}

int
main (void)
{
#ifdef __APPLE__
    int darwin = 1;
#else
    int darwin = 0;
#endif

    assert (run (2, 0) == 2 && sends == 1 && !options);
    assert (run (1, 0) == 1 && sends == 1 && !options);
    assert (run (-EIO, 0) == -1 && sends == 1 && !options);
    assert (run (-2, 0) == -2 && sends == 1 && !options);

    /* The buffer grows to the size of the rejected datagram, then once more. */
    assert (run (-EMSGSIZE, 2) == (darwin ? 2 : -1));
    assert (sends == 1 + darwin && options == darwin);
    assert (space == (darwin ? 48011 : 0));
    assert (run (-EMSGSIZE, -EMSGSIZE) == -1);
    assert (sends == 1 + darwin && options == darwin);
    refuse = 1;
    assert (run (-EMSGSIZE, 2) == -1);
    assert (sends == 1 && options == darwin);

    printf ("PASS: %s send function, at most one repeated call\n",
            darwin ? "Darwin" : "plain");

    return 0;
}
