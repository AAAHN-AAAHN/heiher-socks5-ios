/*
 * Addresses, headers and the choice of the client peer. The real relay loop runs
 * on a scripted queue of datagrams, so that a system that reports IPv4 senders
 * as AF_INET is tested everywhere.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>

#include "hev-socks5-misc.h"

enum
{
    FRONT = 19,
    BACK = 23,
};

typedef struct
{
    const char *ip;
    int port;
    int scope;
    unsigned char data[300];
    size_t len;
    int cut;
} Datagram;

static Datagram queue[64];
static int queue_fd, head, tail;
static int sent_front, sent_back, connects, connect_error, named, darwin;
static Datagram out[64];
static struct sockaddr_in6 connected;

static ssize_t
test_recv (int fd, void *buf, size_t len, int flags, HevTaskIOYielder yielder,
           void *data)
{
    if (fd == queue_fd && (flags & MSG_PEEK) && head < tail) {
        if (!(flags & MSG_TRUNC) && queue[head].len > len)
            return len;
        return queue[head].len;
    }
    errno = EAGAIN;
    return -1;
}

static void
sender (const Datagram *datagram, struct sockaddr_storage *addr, socklen_t *len)
{
    struct sockaddr_in6 *in6 = (struct sockaddr_in6 *)addr;
    struct sockaddr_in *in = (struct sockaddr_in *)addr;

    memset (addr, 0, sizeof (*addr));
    if (strchr (datagram->ip, ':')) {
        in6->sin6_family = AF_INET6;
        in6->sin6_port = htons (datagram->port);
        in6->sin6_scope_id = datagram->scope;
        assert (inet_pton (AF_INET6, datagram->ip, &in6->sin6_addr) == 1);
        *len = sizeof (*in6);
    } else if (darwin) {
        in->sin_family = AF_INET;
        in->sin_port = htons (datagram->port);
        assert (inet_pton (AF_INET, datagram->ip, &in->sin_addr) == 1);
        *len = sizeof (*in);
    } else {
        in6->sin6_family = AF_INET6;
        in6->sin6_port = htons (datagram->port);
        in6->sin6_addr.s6_addr[10] = in6->sin6_addr.s6_addr[11] = 0xff;
        assert (inet_pton (AF_INET, datagram->ip,
                           &in6->sin6_addr.s6_addr[12]) == 1);
        *len = sizeof (*in6);
    }
}

static ssize_t
test_recvmsg (int fd, struct msghdr *mh, int flags, HevTaskIOYielder yielder,
              void *data)
{
    struct sockaddr_storage addr;
    Datagram *datagram;
    size_t len;

    if (fd != queue_fd || head == tail) {
        errno = EAGAIN;
        return -1;
    }

    datagram = &queue[head++];
    len = datagram->len;
    if (len > mh->msg_iov->iov_len)
        len = mh->msg_iov->iov_len;
    memcpy (mh->msg_iov->iov_base, datagram->data, len);
    mh->msg_flags = (datagram->cut || len < datagram->len) ? MSG_TRUNC : 0;
    if (mh->msg_name) {
        socklen_t alen;

        /* The length of an earlier, shorter address must not stay behind. */
        assert (mh->msg_namelen == sizeof (struct sockaddr_in6));
        sender (datagram, &addr, &alen);
        memcpy (mh->msg_name, &addr, alen);
        mh->msg_namelen = alen;
        named++;
    }

    return len;
}

static int
test_connect (int fd, const struct sockaddr *addr, socklen_t len,
              HevTaskIOYielder yielder, void *data)
{
    assert (fd == FRONT && len == sizeof (connected));
    if (connect_error) {
        connect_error--;
        errno = EACCES;
        return -1;
    }
    memcpy (&connected, addr, len);
    assert (connected.sin6_family == AF_INET6);
    connects++;

    return 0;
}

static int
test_sendmmsg (int fd, void *vec, unsigned int num, int flags,
               HevTaskIOYielder yielder, void *data)
{
    struct msghdr *mh = &((struct mmsghdr *)vec)->msg_hdr;
    Datagram *datagram = &out[sent_front + sent_back];
    size_t i;

    assert (num && sent_front + sent_back < 64);
    datagram->len = 0;
    for (i = 0; i < mh->msg_iovlen; i++) {
        memcpy (datagram->data + datagram->len, mh->msg_iov[i].iov_base,
                mh->msg_iov[i].iov_len);
        datagram->len += mh->msg_iov[i].iov_len;
    }
    if (fd == FRONT)
        sent_front++;
    else
        sent_back++;

    return 1;
}

static int
test_yielder (HevTaskYieldType type, void *data)
{
    assert (type == HEV_TASK_YIELD);
    return 0;
}

#define hev_task_io_socket_recv test_recv
#define hev_task_io_socket_recvmsg test_recvmsg
#define hev_task_io_socket_connect test_connect
#define hev_task_io_socket_sendmmsg test_sendmmsg
#define hev_socks5_task_io_yielder test_yielder
#include "hev-socks5-udp.c"

static int
get_fd (HevSocks5UDP *self)
{
    return FRONT;
}

static void *
get_iface (HevObject *self, void *type)
{
    static HevSocks5UDPIface iface = { .get_fd = get_fd };

    return &iface;
}

static int
bind_any (HevSocks5 *self, int fd, const struct sockaddr *dest)
{
    return 0;
}

static HevSocks5Class klass = { .base.iface = get_iface, .binder = bind_any };
static HevSocks5 self;

/* A UDP association of a client that did not name its port. */
static void
associate (const char *ip, int scope)
{
    struct sockaddr_storage addr;
    socklen_t len;
    int saved = darwin;

    memset (&self, 0, sizeof (self));
    HEV_OBJECT (&self)->klass = &klass.base;
    self.type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    self.timeout = 1000;
    darwin = 0;
    sender (&(Datagram){ .ip = ip, .scope = scope }, &addr, &len);
    darwin = saved;
    memcpy (&self.udp_peer, &addr, sizeof (self.udp_peer));
    head = tail = connects = sent_front = sent_back = named = 0;
}

/* header is RSV, FRAG and address, the payload tells the datagrams apart. */
static Datagram *
put (const char *ip, int port, const char *header, size_t len, char payload)
{
    Datagram *datagram = &queue[tail++];

    assert (tail <= 64 && len < sizeof (datagram->data));
    *datagram = (Datagram){ .ip = ip, .port = port, .len = len + 1 };
    memcpy (datagram->data, header, len);
    datagram->data[len] = payload;

    return datagram;
}

static void
relay (int fd, int count)
{
    HevSocks5UDPBuffer buffer = { 0 };
    HevSocks5UDPStage stage;
    int res_f = 1, res_b = 1;
    int bind = 1;

    queue_fd = fd;
    hev_socks5_set_udp_copy_buffer_nums (count);
    hev_socks5_udp_stage_init ((HevSocks5UDP *)&self, &stage);
    assert (!udp_splice_active ((HevSocks5UDP *)&self, BACK, &res_f, &res_b,
                                &bind, &stage, &buffer));
    assert (head == tail && !buffer.steps);
}

#define VALID "\0\0\0\1\x7f\0\0\1\0\x35"

static void
normalization (void)
{
    struct
    {
        uint64_t before;
        struct sockaddr_in6 addr;
        uint64_t after;
    } guard;
    int port;

    for (port = 0; port <= UINT16_MAX; port++) {
        struct sockaddr_in in = { .sin_family = AF_INET };
        struct sockaddr_in6 same;

        in.sin_port = htons (port);
        in.sin_addr.s_addr = htonl (0xc0000000u | port);
        memset (&guard, 0xa5, sizeof (guard));
        memcpy (&guard.addr, &in, sizeof (in));
        udp_addr_normalize (&guard.addr);
        assert (guard.before == UINT64_C (0xa5a5a5a5a5a5a5a5));
        assert (guard.after == UINT64_C (0xa5a5a5a5a5a5a5a5));
        assert (guard.addr.sin6_family == AF_INET6);
        assert (guard.addr.sin6_port == in.sin_port);
        assert (IN6_IS_ADDR_V4MAPPED (&guard.addr.sin6_addr));
        assert (!memcmp (&guard.addr.sin6_addr.s6_addr[12], &in.sin_addr, 4));
        assert (!guard.addr.sin6_flowinfo && !guard.addr.sin6_scope_id);

        guard.addr.sin6_scope_id = guard.addr.sin6_flowinfo = port;
        same = guard.addr;
        udp_addr_normalize (&guard.addr);
        assert (!memcmp (&same, &guard.addr, sizeof (same)));
    }
    puts ("PASS: address and port of 65536 IPv4 senders, IPv6 is untouched");
}

static void
first_peer (const char *ip, const char *foreign, int count)
{
    static const struct
    {
        const char *header;
        size_t len;
    } invalid[] = {
        { "\1\0\0\1\x7f\0\0\1\0\x35", 10 },
        { "\0\1\0\1\x7f\0\0\1\0\x35", 10 },
        { "\0\0\1\1\x7f\0\0\1\0\x35", 10 },
        { "\0\0", 2 },
        { VALID, 8 },
        { VALID, 6 },
        { "\0\0\0\2\x7f\0\0\1\0\x35", 10 },
        { "\0\0\0\x11\x7f\0\0\1\0\x35\x7f\0\0\1\0\x35", 16 },
        { "\0\0\0\3\0\0\x35", 7 },
        { "\0\0\0\3\3a\0b\0\x35", 10 },
        { "\0\0\0\3\4abc\0\x35", 9 },
    };
    struct sockaddr_storage addr;
    socklen_t len;
    size_t i;
    int saved;

    /* Nothing but invalid datagrams: the client is still unknown. */
    associate (ip, 0);
    for (i = 0; i < sizeof (invalid) / sizeof (invalid[0]); i++)
        put (ip, 1000, invalid[i].header, invalid[i].len, 'x');
    put (ip, 1000, VALID, 10, 'x')->cut = 1;
    put (foreign, 1000, VALID, 10, 'x');
    relay (FRONT, count);
    assert (!connects && !sent_back);
    assert (!self.udp_associated && !self.udp_peer.sin6_port);

    /* The first valid one of the client decides, foreign ones go alone. */
    put (foreign, 2000, VALID, 10, 'x');
    put (ip, 1000, "\0\0\x80\1\x7f\0\0\1\0\x35", 10, 'x');
    put (ip, 2000, VALID, 10, 'a');
    for (i = 0; i < 12; i++) {
        put (foreign, 2000, VALID, 10, 'x');
        put (ip, 3000, VALID, 10, 'x');
        put (ip, 2000, "\0\0\1\1\x7f\0\0\1\0\x35", 10, 'x');
    }
    put (ip, 2000, VALID, 10, 'b');
    relay (FRONT, count);
    assert (connects == 1 && sent_back == 2);
    assert (out[0].data[0] == 'a' && out[1].data[0] == 'b');
    assert (out[0].len == 1 && out[1].len == 1);
    saved = darwin;
    darwin = 0;
    sender (&(Datagram){ .ip = ip, .port = 2000 }, &addr, &len);
    darwin = saved;
    assert (!memcmp (&connected, &addr, len));

    /* The empty queue proves that connect() now filters: no more addresses. */
    assert (self.udp_associated);
    named = 0;
    put (ip, 2000, VALID, 10, 'c');
    relay (FRONT, count);
    assert (!named && sent_back == 3 && connects == 1);

    /* A failed connect() drops its datagram, the client can try again. */
    associate (ip, 0);
    connect_error = 1;
    put (ip, 4000, VALID, 10, 'x');
    put (ip, 5000, VALID, 10, 'a');
    relay (FRONT, count);
    assert (connects == 1 && sent_back == 1 && out[0].data[0] == 'a');
    assert (connected.sin6_port == htons (5000));
}

static void
scopes (void)
{
    associate ("fe80::1", 2);
    put ("fe80::1", 2000, VALID, 10, 'x')->scope = 3;
    put ("fe80::1", 2000, VALID, 10, 'a')->scope = 2;
    relay (FRONT, 10);
    assert (connects == 1 && sent_back == 1 && out[0].data[0] == 'a');
    assert (connected.sin6_scope_id == 2);
    puts ("PASS: link-local clients are told apart by their scope");
}

/* Every value of every reserved byte, before and after the peer is known. */
static void
headers (void)
{
    char header[] = VALID;
    int known, field, value;

    for (known = 0; known < 2; known++) {
        for (field = 0; field < 3; field++) {
            for (value = 1; value <= UINT8_MAX; value++) {
                associate ("192.0.2.1", 0);
                if (known)
                    put ("192.0.2.1", 1000, VALID, 10, 'a');
                header[field] = value;
                put ("192.0.2.1", 1000, header, 10, 'x');
                header[field] = 0;
                relay (FRONT, 1);
                assert (connects == known && sent_back == known);
            }
        }
    }
    puts ("PASS: 1530 datagrams with a reserved or fragment byte are dropped");
}

/* A name inside a buffer that ends with the datagram. */
static void
names (void)
{
    static const struct
    {
        const char *name;
        int len;
        int cut;
        int valid;
    } cases[] = {
        { "127.0.0.1", 9, 0, 1 },
        { "127.0.0.1", 9, 1, 0 },
        { "127.0.0.1", 9, 3, 0 },
        { "", 0, 0, 0 },
        { "\0", 1, 0, 0 },
        { "127.0.0.1\0", 10, 0, 0 },
        { "127.0.0.1\0x", 11, 0, 0 },
    };
    size_t i;

    for (i = 0; i < sizeof (cases) / sizeof (cases[0]); i++) {
        size_t size = 7 + cases[i].len - cases[i].cut;
        HevSocks5UDPMsg msg = { .len = size };
        Datagram *datagram;

        associate ("192.0.2.1", 0);
        datagram = &queue[tail++];
        *datagram = (Datagram){ .ip = "192.0.2.1", .port = 1000, .len = size };
        datagram->data[3] = HEV_SOCKS5_ADDR_TYPE_NAME;
        datagram->data[4] = cases[i].len;
        memcpy (datagram->data + 5, cases[i].name, cases[i].len);
        datagram->data[6 + cases[i].len] = 53;
        queue_fd = FRONT;
        msg.buf = malloc (size);
        assert (msg.buf);
        datagram->data[0] = 0;
        assert (hev_socks5_udp_recvmmsg_buf ((HevSocks5UDP *)&self, &msg, 1, 1,
                                             &(HevSocks5UDPBuffer){ 0 }) == 1);
        assert (!!msg.addr == cases[i].valid && connects == cases[i].valid);
        free (cases[i].valid ? (char *)msg.addr - 3 : msg.buf);
    }
    puts ("PASS: names that are cut, empty or contain NUL choose no peer");
}

/* Replies name the real sender, with IPv4 and IPv6 in the same vector. */
static void
replies (int count)
{
    int i;

    associate ("192.0.2.1", 0);
    self.udp_associated = 1;
    for (i = 0; i < 40; i++)
        put (i % 3 ? "198.51.100.7" : "2001:db8::7", 5300 + i, "", 0, i);
    relay (BACK, count);
    assert (sent_front == 40);
    for (i = 0; i < 40; i++) {
        static const unsigned char v4[] = { 0, 0, 0, 1, 198, 51, 100, 7 };
        static const unsigned char v6[] = { 0, 0, 0, 4, 0x20, 1, 0xd, 0xb8 };
        const unsigned char *tail = out[i].data + (i % 3 ? 8 : 20);

        assert (out[i].len == (i % 3 ? 11 : 23));
        assert (!memcmp (out[i].data, i % 3 ? v4 : v6, 8));
        assert (tail[0] * 256 + tail[1] == 5300 + i && tail[2] == i);
    }
}

int
main (void)
{
#if defined(__linux__) && defined(UDP_SEGMENT)
    /* Every reply on its own, udp_gso.c tests the groups. */
    udp_gso_max_size = 0;
#endif

    normalization ();
    for (darwin = 0; darwin < 2; darwin++) {
        int count;

        for (count = 1; count <= 10; count += 3) {
            first_peer ("192.0.2.1", "192.0.2.2", count);
            first_peer ("192.0.2.1", "2001:db8::1", count);
            first_peer ("2001:db8::1", "192.0.2.1", count);
            first_peer ("2001:db8::1", "2001:db8::2", count);
            replies (count);
        }
    }
    puts ("PASS: only the first valid datagram of the client fixes the peer");
    puts ("PASS: replies of mixed families carry their sender");
    scopes ();
    headers ();
    names ();

    return 0;
}
