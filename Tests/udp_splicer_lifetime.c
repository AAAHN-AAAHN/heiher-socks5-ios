/*
 * Start and end of whole associations: the unchanged relay function in a real
 * task with real sockets. Only failures and counters are added.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>
#include <hev-memory-allocator.h>

#include "hev-socks5-misc.h"

static int reads, allocations, blocks, fail_allocation, fail_fd;

static ssize_t
test_recv (int fd, void *buf, size_t len, int flags, HevTaskIOYielder yielder,
           void *data)
{
    reads++;
    return hev_task_io_socket_recv (fd, buf, len, flags, yielder, data);
}

static int
test_add_fd (HevTask *task, int fd, unsigned int events)
{
    return fd == fail_fd ? -1 : hev_task_add_fd (task, fd, events);
}

static int
test_mod_fd (HevTask *task, int fd, unsigned int events)
{
    return fd == fail_fd ? -1 : hev_task_mod_fd (task, fd, events);
}

static void *
test_malloc (size_t size)
{
    allocations++;
    if (fail_allocation)
        return NULL;
    blocks++;
    return hev_malloc (size);
}

static void
test_free (void *ptr)
{
    assert (ptr);
    blocks--;
    hev_free (ptr);
}

#define hev_task_io_socket_recv test_recv
#define hev_task_add_fd test_add_fd
#define hev_task_mod_fd test_mod_fd
#define hev_malloc test_malloc
#define hev_free test_free
#include "hev-socks5-udp.c"
#undef hev_task_io_socket_recv
#undef hev_task_add_fd
#undef hev_task_mod_fd
#undef hev_malloc
#undef hev_free

typedef struct
{
    const char *name;
    int tcp; /* UDP-in-TCP instead of UDP-in-UDP. */
    int sizes[4]; /* Requests, terminated by 0. */
    int late; /* The last request follows the delivery of the first. */
    int close; /* The client finishes its stream behind the last request. */
    int cut; /* The last frame misses these bytes. */
    int unread; /* The client leaves a reply unread until its write ends. */
    int answer; /* A reply arrives after 50 ms and reaches the client. */
    int no_memory; /* Every allocation fails. */
    int no_bind; /* The bind of the destination socket fails. */
    int no_fd; /* Registration of the client (1) or other (2) fails. */
    int stop; /* The server stops the association after 50 ms. */
    int result;
    unsigned int passed; /* The requests that reach the destination, as bits. */
    int idle; /* It ends by the timeout, otherwise earlier. */
} Case;

static const Case cases[] = {
    { .name = "no datagram", .idle = 1 },
    { .name = "no frame", .tcp = 1, .idle = 1 },
    { .name = "client fd not registered",
      .sizes = { 5 },
      .no_fd = 1,
      .result = -1 },
    { .name = "destination fd not registered",
      .sizes = { 5 },
      .no_fd = 2,
      .result = -1 },
    { .name = "bind failure", .sizes = { 5, 6 }, .no_bind = 1 },
    { .name = "bind failure of a frame",
      .tcp = 1,
      .sizes = { 5, 6 },
      .no_bind = 1 },
    { .name = "requests", .sizes = { 5, 48001, 6 }, .passed = 7, .idle = 1 },
    { .name = "frames",
      .tcp = 1,
      .sizes = { 5, 48001, 6 },
      .passed = 7,
      .idle = 1 },
    { .name = "reply that the client does not read",
      .tcp = 1,
      .sizes = { 5 },
      .unread = 1,
      .passed = 1,
      .idle = 1 },
    { .name = "first datagram, then close",
      .sizes = { 5 },
      .close = 1,
      .passed = 1 },
    { .name = "large first datagram, then close",
      .sizes = { 48001 },
      .close = 1,
      .passed = 1 },
    { .name = "later datagram, then close",
      .sizes = { 5, 6 },
      .late = 1,
      .close = 1,
      .passed = 3 },
    { .name = "first frame, then close",
      .tcp = 1,
      .sizes = { 5 },
      .close = 1,
      .answer = 1,
      .passed = 1,
      .idle = 1 },
    { .name = "later frame, then close",
      .tcp = 1,
      .sizes = { 5, 48001 },
      .late = 1,
      .close = 1,
      .answer = 1,
      .passed = 3,
      .idle = 1 },
    { .name = "close without a datagram", .close = 1 },
    { .name = "close without a frame", .tcp = 1, .close = 1 },
    { .name = "cut first frame, then close",
      .tcp = 1,
      .sizes = { 5 },
      .close = 1,
      .cut = 3 },
    { .name = "cut later frame, then close",
      .tcp = 1,
      .sizes = { 5, 48001 },
      .late = 1,
      .close = 1,
      .cut = 3,
      .passed = 1 },
    { .name = "cut frame behind two, then close",
      .tcp = 1,
      .sizes = { 5, 6, 48001 },
      .close = 1,
      .cut = 3,
      .passed = 3 },
    { .name = "cut frame behind a large one",
      .tcp = 1,
      .sizes = { 5, 48001, 6 },
      .close = 1,
      .cut = 3,
      .passed = 3 },
    { .name = "no memory for a datagram",
      .sizes = { 48001, 5 },
      .no_memory = 1,
      .passed = 2,
      .idle = 1 },
    { .name = "no memory for the first frame",
      .tcp = 1,
      .sizes = { 48001 },
      .no_memory = 1 },
    { .name = "no memory for a later frame",
      .tcp = 1,
      .sizes = { 5, 48001 },
      .late = 1,
      .close = 1,
      .no_memory = 1,
      .passed = 1 },
    { .name = "no memory behind two frames",
      .tcp = 1,
      .sizes = { 5, 6, 48001 },
      .no_memory = 1,
      .passed = 3 },
    { .name = "stop", .sizes = { 48001 }, .stop = 1, .passed = 1 },
    { .name = "stop before any datagram", .stop = 1 },
};

enum
{
    TIMEOUT = 700,
};

static const Case *test;
static unsigned char bytes[48001];
static HevSocks5 self;
static HevTask *relay_task;
static int control[2], front, client, relay, destination;
static struct sockaddr_in6 source, target;
static int binds, result, returned, elapsed;

static int
get_fd (HevSocks5UDP *udp)
{
    return front;
}

static void *
get_iface (HevObject *object, void *type)
{
    static HevSocks5UDPIface iface = { .get_fd = get_fd };

    return &iface;
}

static int
test_bind (HevSocks5 *socks, int fd, const struct sockaddr *dest)
{
    assert (fd == relay);
    binds++;
    if (test->no_bind) {
        errno = EADDRNOTAVAIL;
        return -1;
    }

    return 0;
}

static int
udp_socket (struct sockaddr_in6 *addr)
{
    int size = 512 * 1024;
    socklen_t len = sizeof (*addr);
    int fd;

    fd = hev_task_io_socket_socket (AF_INET6, SOCK_DGRAM, 0);
    assert (fd >= 0);
    assert (!setsockopt (fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof (size)));
    assert (!setsockopt (fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof (size)));
    memset (addr, 0, sizeof (*addr));
    addr->sin6_family = AF_INET6;
    addr->sin6_addr = in6addr_loopback;
    assert (!bind (fd, (struct sockaddr *)addr, len));
    assert (!getsockname (fd, (struct sockaddr *)addr, &len));

    return fd;
}

/* Darwin delivers datagrams on the loopback interface with a delay. */
static int
readable (int fd, int milliseconds)
{
    struct pollfd event = { .fd = fd, .events = POLLIN };

    return poll (&event, 1, milliseconds);
}

static void
request (int size, int cut)
{
    unsigned char head[25] = { 0 };
    ssize_t res;
    struct iovec iov[2] = { { head, 22 }, { bytes, size - cut } };
    struct msghdr mh = { .msg_iov = iov, .msg_iovlen = 2 };

    /* RSV and FRAG, or the lengths of payload and header. */
    if (test->tcp) {
        head[0] = size >> 8;
        head[1] = size;
        head[2] = 22;
    }
    head[3] = HEV_SOCKS5_ADDR_TYPE_IPV6;
    memcpy (head + 4, &target.sin6_addr, 16);
    memcpy (head + 20, &target.sin6_port, 2);
    res = hev_task_io_socket_sendmsg (test->tcp ? control[1] : client, &mh,
                                      MSG_WAITALL, NULL, NULL);
    assert (res == 22 + size - cut);
}

static void
run_relay (void *data)
{
    unsigned int begin = hev_socks5_udp_time_ms ();
    int fds[] = { control[0], front, relay };
    int i;

    result = hev_socks5_udp_splicer ((HevSocks5UDP *)&self, relay);
    elapsed = hev_socks5_udp_time_ms () - begin;
    returned = 1;
    /* The sockets still belong to the caller. */
    for (i = 0; i < 3; i++) {
        hev_task_del_fd (hev_task_self (), fds[i]);
        assert (fcntl (fds[i], F_GETFD) >= 0);
    }
}

static void
reply (const void *data, size_t size)
{
    assert (sendto (destination, data, size, 0, (struct sockaddr *)&source,
                    sizeof (source)) == size);
}

/* The client, the destination and the server while the association runs. */
static void
run_client (void *data)
{
    static unsigned char buf[60000];
    int waited = 0;
    int count;

    for (count = 0; test->sizes[count]; count++)
        ;
    if (test->late) {
        while (recv (destination, buf, sizeof (buf), MSG_PEEK) < 0)
            hev_task_sleep (1);
        request (test->sizes[count - 1], test->cut);
        /* No other task runs until it has arrived. */
        assert (readable (front, 2000) == 1);
        assert (!shutdown (control[1], SHUT_WR));
    }
    while (!returned) {
        if (waited++ == 50) {
            if (test->answer)
                reply ("answer", 6);
            if (test->stop) {
                hev_socks5_set_timeout (&self, 0);
                hev_task_wakeup (relay_task);
            }
        }
        hev_task_sleep (1);
    }
}

static void
run (const Case *value, int buffers)
{
    static HevSocks5Class klass = { .base.iface = get_iface,
                                    .binder = test_bind };
    static unsigned char data[60000];
    struct sockaddr_in6 addr, peer;
    unsigned int passed = 0;
    HevTask *task;
    int i, count;

    test = value;
    assert (!hev_task_system_init ());
    hev_socks5_set_udp_copy_buffer_nums (buffers);
    hev_socks5_set_udp_new_timeout (TIMEOUT);
    hev_socks5_set_udp_timeout (TIMEOUT * 10);
    reads = allocations = blocks = binds = returned = 0;
    fail_allocation = test->no_memory;

    assert (!hev_task_io_socket_socketpair (AF_UNIX, SOCK_STREAM, 0, control));
    for (i = 0; i < 2; i++) {
        int size = test->unread ? 4096 : 512 * 1024;
        assert (!setsockopt (control[i], SOL_SOCKET, SO_SNDBUF, &size,
                             sizeof (size)));
        assert (!setsockopt (control[i], SOL_SOCKET, SO_RCVBUF, &size,
                             sizeof (size)));
    }
    front = control[0];
    client = udp_socket (&peer);
    if (!test->tcp) {
        front = udp_socket (&addr);
        assert (!connect (front, (struct sockaddr *)&peer, sizeof (peer)));
        assert (!connect (client, (struct sockaddr *)&addr, sizeof (addr)));
    }
    relay = udp_socket (&source);
    destination = udp_socket (&target);
    fail_fd = test->no_fd == 1 ? front : test->no_fd == 2 ? relay : -1;
    if (test->unread)
        reply (bytes, sizeof (bytes));

    memset (&self, 0, sizeof (self));
    HEV_OBJECT (&self)->klass = &klass.base;
    self.fd = control[0];
    self.type = test->tcp ? HEV_SOCKS5_TYPE_UDP_IN_TCP :
                            HEV_SOCKS5_TYPE_UDP_IN_UDP;
    self.timeout = -1;
    self.udp_associated = 1;

    for (count = 0; test->sizes[count]; count++)
        ;
    for (i = 0; i < count - !!test->late; i++) {
        request (test->sizes[i], i == count - 1 ? test->cut : 0);
        assert (readable (front, 2000) == 1);
    }
    if (test->close && !test->late)
        assert (!shutdown (control[1], SHUT_WR));

    relay_task = hev_task_new (65536);
    task = hev_task_new (65536);
    assert (relay_task && task);
    if (!test->tcp)
        assert (!hev_task_add_fd (relay_task, control[0], POLLIN));
    hev_task_run (relay_task, run_relay, NULL);
    hev_task_run (task, run_client, NULL);
    hev_task_system_run ();

    while (readable (destination, passed == test->passed ? 20 : 2000)) {
        ssize_t len = recv (destination, data, sizeof (data), 0);

        for (i = 0; i < count; i++) {
            if (test->sizes[i] == len && !memcmp (data, bytes, len))
                break;
        }
        assert (i < count && !(passed & 1 << i));
        passed |= 1 << i;
    }
    printf ("%-32s result=%d elapsed=%d reads=%d allocations=%d left=%d "
            "passed=%u binds=%d\n",
            test->name, result, elapsed, reads, allocations, blocks, passed,
            binds);
    fflush (stdout);
    assert (result == test->result && passed == test->passed && !blocks);
    if (test->answer) {
        ssize_t len = recv (control[1], data, sizeof (data), 0);

        assert (len > 6 && !memcmp (data + len - 6, "answer", 6));
    }
    /* An established association would have ten times this timeout. */
    if (test->idle)
        assert (elapsed >= TIMEOUT && elapsed < TIMEOUT * 5);
    else
        assert (elapsed < TIMEOUT);
    /* An idle association sleeps. */
    assert (reads < 60);
    if (test->no_fd)
        assert (!reads && !allocations && !binds);
    else
        assert (binds == (passed || test->no_bind));

    close (control[0]);
    close (control[1]);
    if (!test->tcp)
        close (front);
    close (client);
    close (relay);
    close (destination);
    hev_task_system_fini ();
}

int
main (void)
{
    size_t i;

    signal (SIGPIPE, SIG_IGN);
    for (i = 0; i < sizeof (bytes); i++)
        bytes[i] = i % 251;
    for (i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
        run (&cases[i], 2);
        run (&cases[i], 10);
    }
    puts ("PASS: start, end, failures and memory of whole associations");

    return 0;
}
