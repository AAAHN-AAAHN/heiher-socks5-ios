/*
 * UDP-in-TCP framing and both forward functions, with scripted I/O: every cut of
 * a frame, every header, and every result of a send.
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
    CONTROL = 29,
};

/* The stream from the client and what the relay writes back to it. */
static unsigned char wire[140000], sent[140000];
static size_t available, consumed, first_piece, emitted;
static ssize_t end_result, send_result;
static int bodies, stream_sends;

/* Datagrams from the destination and scripted results of datagram sends. */
static const unsigned int lengths[] = { 7, 0, 23, 31 };
static unsigned char payloads[4][31];
static int replies;

typedef struct
{
    unsigned int offered;
    int result;
} Call;

static const Call *calls;
static int call_count, call_index;
static unsigned int delivered, unresolved, truncated;
static int binds, bind_result, resolved;
static int receive_errors, receive_errno;

static ssize_t
take (void *buf, size_t len)
{
    if (len > available - consumed)
        len = available - consumed;
    if (!len) {
        errno = EAGAIN;
        return end_result;
    }
    memcpy (buf, wire + consumed, len);
    consumed += len;

    return len;
}

static ssize_t
test_recv (int fd, void *buf, size_t len, int flags, HevTaskIOYielder yielder,
           void *data)
{
    if (receive_errors && (flags & MSG_PEEK)) {
        receive_errors--;
        errno = receive_errno;
        return -1;
    }
    if (fd == CONTROL)
        return 0;
    if (fd == BACK) {
        assert (flags & MSG_PEEK);
        if (replies < 4)
            return lengths[replies];
        errno = EAGAIN;
        return -1;
    }

    assert (fd == FRONT && len <= 5);
    if (!(flags & MSG_WAITALL) && len > first_piece)
        len = first_piece;

    return take (buf, len);
}

static ssize_t
test_recvmsg (int fd, struct msghdr *mh, int flags, HevTaskIOYielder yielder,
              void *data)
{
    ssize_t total = 0;
    int i;

    if (fd == BACK) {
        struct sockaddr_in6 addr = { .sin6_family = AF_INET6 };

        assert (replies < 4 && mh->msg_namelen == sizeof (addr));
        addr.sin6_port = htons (100 + replies);
        addr.sin6_addr.s6_addr[10] = addr.sin6_addr.s6_addr[11] = 0xff;
        memcpy (mh->msg_name, &addr, sizeof (addr));
        memcpy (mh->msg_iov->iov_base, payloads[replies], lengths[replies]);
        mh->msg_flags = truncated & (1 << replies) ? MSG_TRUNC : 0;
        return lengths[replies++];
    }

    assert (fd == FRONT && flags == MSG_WAITALL && mh->msg_iovlen == 2);
    bodies++;
    for (i = 0; i < 2; i++) {
        struct iovec *iov = &mh->msg_iov[i];
        ssize_t res;

        if (!iov->iov_len)
            continue;
        res = take (iov->iov_base, iov->iov_len);
        if (res <= 0)
            return total ? total : res;
        total += res;
        if ((size_t)res < iov->iov_len)
            break;
    }

    return total;
}

static ssize_t
test_sendmsg (int fd, const struct msghdr *mh, int flags,
              HevTaskIOYielder yielder, void *data)
{
    int i;

    assert (fd == FRONT && flags == MSG_WAITALL);
    stream_sends++;
    emitted = 0;
    for (i = 0; i < mh->msg_iovlen; i++) {
        memcpy (sent + emitted, mh->msg_iov[i].iov_base,
                mh->msg_iov[i].iov_len);
        emitted += mh->msg_iov[i].iov_len;
    }
    errno = EIO;

    return send_result;
}

/* The next call must offer exactly the datagrams of the script. */
static int
test_sendmmsg (int fd, void *vec, unsigned int num, int flags,
               HevTaskIOYielder yielder, void *data)
{
    const Call *call = &calls[call_index++];
    unsigned int index = 0;
    int id;

    assert (call_index <= call_count && flags == MSG_WAITALL);
    for (id = 0; id < 4; id++) {
        struct msghdr *mh;
        struct iovec *iov;

        if (!(call->offered & (1 << id)))
            continue;
        assert (index < num);
        mh = &((struct mmsghdr *)vec)[index].msg_hdr;
        iov = &mh->msg_iov[mh->msg_iovlen - 1];
        assert (iov->iov_len == lengths[id]);
        assert (!memcmp (iov->iov_base, payloads[id], lengths[id]));
        if (fd == BACK) {
            struct sockaddr_in6 *addr = mh->msg_name;
            assert (mh->msg_iovlen == 1 && addr->sin6_port == htons (100 + id));
        } else {
            const HevSocks5Addr *addr = mh->msg_iov[1].iov_base;
            assert (mh->msg_iovlen == 3 && addr->ipv4.port == htons (100 + id));
        }
        if ((int)index < call->result)
            delivered |= 1 << id;
        index++;
    }
    assert (index == num);
    errno = EIO;

    return call->result;
}

static int
test_resolve (const HevSocks5Addr *addr, struct sockaddr_in6 *saddr,
              int *family)
{
    int id = resolved++ % 4;

    if (unresolved & (1 << id))
        return -1;

    saddr->sin6_family = AF_INET6;
    saddr->sin6_port = htons (100 + id);

    return 0;
}

#define hev_task_io_socket_recv test_recv
#define hev_task_io_socket_recvmsg test_recvmsg
#define hev_task_io_socket_sendmsg test_sendmsg
#define hev_task_io_socket_sendmmsg test_sendmmsg
#define hev_socks5_addr_into_sockaddr6 test_resolve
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
test_bind (HevSocks5 *self, int fd, const struct sockaddr *dest)
{
    int id = 0;

    while (unresolved & (1 << id))
        id++;
    assert (fd == BACK);
    assert (((struct sockaddr_in6 *)dest)->sin6_port == htons (100 + id));
    binds++;

    return bind_result;
}

static HevSocks5Class klass = { .base.iface = get_iface, .binder = test_bind };
static HevSocks5 base;
#define self ((HevSocks5UDP *)&base)

static void
associate (int type)
{
    memset (&base, 0, sizeof (base));
    HEV_OBJECT (&base)->klass = &klass.base;
    base.fd = CONTROL;
    base.type = type;
    base.timeout = 1000;
    base.udp_associated = 1;
}

static void
reset (int type)
{
    associate (type);
    available = consumed = 0;
    first_piece = 5;
    end_result = -1;
    replies = 4;
    call_index = 0;
    delivered = unresolved = truncated = 0;
    binds = bind_result = resolved = bodies = stream_sends = 0;
}

static size_t
frame (unsigned char *out, int atype, const void *data, size_t len)
{
    int addrlen = atype == HEV_SOCKS5_ADDR_TYPE_IPV4 ? 7 :
                  atype == HEV_SOCKS5_ADDR_TYPE_IPV6 ? 19 :
                                                       252;

    out[0] = len >> 8;
    out[1] = len;
    out[2] = 3 + addrlen;
    memset (out + 3, 'n', addrlen);
    out[3] = atype;
    /* The longest name that the one byte header length can announce. */
    if (atype == HEV_SOCKS5_ADDR_TYPE_NAME)
        out[4] = 248;
    memcpy (out + 3 + addrlen, data, len);

    return 3 + addrlen + len;
}

/* One frame that is cut somewhere, behind a complete one or alone. */
static void
receive (int atype, size_t len, size_t cut, int before, int managed)
{
    static unsigned char data[65535], space[2][70000];
    HevSocks5UDPBuffer buffer = { 0 };
    HevSocks5UDPMsg msg[2];
    size_t head, total;
    int i, res;

    associate (HEV_SOCKS5_TYPE_UDP_IN_TCP);
    for (i = 0; i < 2; i++) {
        msg[i].buf = space[i];
        msg[i].len = managed ? UDP_BUF_SIZE : sizeof (space[i]);
    }
    for (i = 0; i < len; i++)
        data[i] = i % 251;
    head = before ? frame (wire, HEV_SOCKS5_ADDR_TYPE_IPV4, "before", 6) : 0;
    total = frame (wire + head, atype, data, len);
    if (cut > total)
        cut = total;
    available = head + cut;
    consumed = 0;

    res = hev_socks5_udp_recvmmsg_buf (self, msg, before + 1, 1,
                                       managed ? &buffer : NULL);
    assert (consumed == available);
    /* A pause only counts as silence between two frames. */
    if (cut == total)
        assert (res == before + 1);
    else if (before)
        assert (res == 1);
    else
        assert (cut ? res == -1 && errno == EPIPE : res == end_result);
    if (before)
        assert (msg[0].len == 6 && !memcmp (msg[0].buf, "before", 6));
    if (cut == total) {
        assert (!memcmp (msg[before].addr, wire + head + 3, total - len - 3));
        assert (msg[before].len == len);
        assert (!memcmp (msg[before].buf, data, len));
    }
    /* More than 1500 bytes are on the heap, only when they are needed. */
    if (managed && total - 3 > UDP_BUF_SIZE && cut >= 5) {
        unsigned int age;

        assert (buffer.steps == (total - 3 + 499) / 500 - 3);
        /* Only a frame that arrived completely needed the memory. */
        age = hev_socks5_udp_time_ms () - buffer.need_ts[buffer.steps - 1];
        assert ((age < UDP_BUFFER_HOLD_SECONDS * 1000) == (cut == total));
        hev_free (buffer.need_ts);
    } else {
        assert (!buffer.steps);
    }
    /* What arrives later is no new frame. */
    if (cut && cut < total) {
        available = head + total;
        res = hev_socks5_udp_recvmmsg (self, msg, 1, 1);
        assert (res == -1 && errno == EPIPE && consumed == head + cut);
    }
}

static void
receive_frames (void)
{
    static const int types[] = { HEV_SOCKS5_ADDR_TYPE_IPV4,
                                 HEV_SOCKS5_ADDR_TYPE_NAME,
                                 HEV_SOCKS5_ADDR_TYPE_IPV6 };
    static const int sizes[] = { 0,    1,    1248,  1249,  1481,  1482, 1493,
                                 1494, 1500, 30001, 48001, 65283, 65535 };
    size_t i, j, cut;
    int before, managed;

    reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
    for (i = 0; i < 3; i++) {
        for (before = 0; before < 2; before++) {
            for (managed = 0; managed < 2; managed++) {
                for (first_piece = 1; first_piece <= 5; first_piece++) {
                    for (j = 0; j < sizeof (sizes) / sizeof (sizes[0]); j++)
                        receive (types[i], sizes[j], SIZE_MAX, before, managed);
                }
                first_piece = 2;
                for (end_result = 0; end_result >= -2; end_result--) {
                    for (cut = 0; cut < 2048; cut++)
                        receive (types[i], 2048, cut, before, managed);
                }
            }
        }
    }
    puts ("PASS: frames up to 65535 bytes, none is lost before a cut one");
}

/* A header length that differs from the address moves its port or payload. */
static void
frame_headers (void)
{
    unsigned char space[UDP_BUF_SIZE];
    int type, length, passed = 0;

    reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
    end_result = 0;
    for (type = 0; type <= UINT8_MAX; type++) {
        for (length = 0; length <= UINT8_MAX; length++) {
            HevSocks5UDPMsg msg = { .buf = space, .len = sizeof (space) };
            HevSocks5UDPBuffer buffer = { 0 };

            associate (HEV_SOCKS5_TYPE_UDP_IN_TCP);
            memcpy (wire, (unsigned char[]){ 0, 1, length, type, 248 }, 5);
            available = 5;
            consumed = bodies = 0;
            assert (hev_socks5_udp_recvmmsg_buf (self, &msg, 1, 1, &buffer) ==
                    -1);
            assert (consumed == 5 && !buffer.steps);
            assert (bodies ==
                    (length == 3 + hev_socks5_addr_len ((void *)(wire + 3)) &&
                     length > 3));
            passed += bodies;
        }
    }
    assert (passed == 5);
    puts ("PASS: only the 5 consistent ones of 65536 frame headers are read");
}

static int
forward (int count)
{
    char buf[UDP_BUF_SIZE * 2 * count];
    HevSocks5UDPBuffer buffer = { 0 };
    int bind = binds && !bind_result;
    int res;

    res = hev_socks5_udp_fwd_f (self, BACK, buf, count, &bind, &buffer);
    assert (bind == (binds && !bind_result) && !buffer.steps);

    return res;
}

static int
backward (void)
{
    char buf[UDP_BUF_SIZE * 8];
    struct sockaddr_in6 addr[4];
    struct mmsghdr vec[4] = { 0 };
    struct iovec iov[4];
    HevSocks5UDPBuffer buffer = { 0 };
    int i, res;

    for (i = 0; i < 4; i++) {
        iov[i].iov_base = UDP_BUF_SLOT (buf, 4, i, 1);
        /* Pending replies find the size of a large one, which must not stay. */
        iov[i].iov_len = UDP_BUF_SIZE * (replies ? 1 : 2);
        vec[i].msg_hdr.msg_name = &addr[i];
        vec[i].msg_hdr.msg_namelen = sizeof (addr[i]);
        vec[i].msg_hdr.msg_iov = &iov[i];
        vec[i].msg_hdr.msg_iovlen = 1;
    }
    res = hev_socks5_udp_fwd_b (self, BACK, buf, vec, 4, &buffer);
    for (i = 0; i < 4; i++) {
        assert (iov[i].iov_base == UDP_BUF_SLOT (buf, 4, i, 1));
        assert (iov[i].iov_len == UDP_BUF_SIZE);
        assert (vec[i].msg_hdr.msg_namelen == sizeof (addr[i]));
    }

    return res;
}

/* Bit i is datagram i, its result says how many of the offered ones went. */
static const struct
{
    unsigned int unresolved;
    int bind_result;
    int result;
    unsigned int delivered;
    int count;
    Call calls[4];
} sends[] = {
    { 0, 0, 1, 15, 1, { { 15, 4 } } },
    { 4, 0, 1, 11, 1, { { 11, 3 } } },
    { 9, 0, 1, 6, 1, { { 6, 2 } } },
    { 13, 0, 1, 2, 1, { { 2, 1 } } },
    { 15, 0, 1, 0, 0, { { 0, 0 } } },
    { 0, -1, -1, 0, 0, { { 0, 0 } } },
    /* A failed datagram is skipped, the ones behind it are sent. */
    { 0, 0, 1, 13, 3, { { 15, 1 }, { 14, -1 }, { 12, 2 } } },
    { 0, 0, 1, 4, 4, { { 15, 0 }, { 14, -1 }, { 12, 1 }, { 8, 0 } } },
    { 0, 0, 1, 0, 4, { { 15, -1 }, { 14, -1 }, { 12, -1 }, { 8, -1 } } },
    /* The end of the association stops at once. */
    { 0, 0, -1, 0, 1, { { 15, -2 } } },
    { 0, 0, -1, 1, 2, { { 15, 1 }, { 14, -2 } } },
};

static void
script (size_t i)
{
    calls = sends[i].calls;
    call_count = sends[i].count;
}

/* What follows the four requests, as the number of its bytes. */
enum
{
    NOTHING = 0,
    CUT_HEAD = 3,
    CUT_BODY = 13,
    MALFORMED = 14, /* A whole frame with a wrong header length. */
};

static void
forward_batch (size_t i, int tail, int count)
{
    static const int types[] = { HEV_SOCKS5_ADDR_TYPE_IPV4,
                                 HEV_SOCKS5_ADDR_TYPE_NAME,
                                 HEV_SOCKS5_ADDR_TYPE_IPV6 };
    int j;

    reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
    unresolved = sends[i].unresolved;
    bind_result = sends[i].bind_result;
    script (i);
    for (j = 0; j < 4; j++)
        available += frame (wire + available, types[(i + j) % 3], payloads[j],
                            lengths[j]);
    frame (wire + available, HEV_SOCKS5_ADDR_TYPE_IPV4, "last", 4);
    if (tail == MALFORMED)
        wire[available + 2]--;
    available += tail;

    assert (forward (count) == sends[i].result);
    assert (resolved == 4 && binds == (unresolved != 15));
    assert (call_index == call_count && delivered == sends[i].delivered);
    /* An unusable frame costs none of the others, but it is the last one. */
    if (sends[i].result > 0)
        assert (forward (count) == (tail ? -1 : 0));
}

static void
forward_sends (void)
{
    static const int tails[] = { NOTHING, CUT_HEAD, CUT_BODY, MALFORMED };
    size_t i;
    int j, count;

    /* The batch has room for what follows, or the next one begins with it. */
    for (i = 0; i < sizeof (sends) / sizeof (sends[0]); i++) {
        for (j = 0; j < 4; j++) {
            for (count = 5; count >= 4; count--)
                forward_batch (i, tails[j], count);
        }
    }
    puts ("PASS: requests, a failed one or an unusable frame is lost alone");
}

/* Replies are only of use for a client that has finished sending. */
static void
forward_ends (void)
{
    static const Call first[] = { { 1, 1 } };
    int cut, used;

    for (used = 0; used < 2; used++) {
        for (cut = 0; cut < 10 + lengths[0]; cut++) {
            reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
            calls = first;
            call_count = used;
            if (used) {
                available = frame (wire, HEV_SOCKS5_ADDR_TYPE_IPV4, payloads[0],
                                   lengths[0]);
                assert (forward (1) == 1 && binds == 1);
            }
            end_result = 0;
            frame (wire + available, HEV_SOCKS5_ADDR_TYPE_IPV4, payloads[0],
                   lengths[0]);
            available += cut;
            assert (forward (4) == (used && !cut ? -2 : -1));
            assert (call_index == call_count && delivered == used);
        }
    }
    puts ("PASS: the end of the stream between two frames is not an error");
}

static void
backward_sends (void)
{
    size_t i, total = 0;

#if defined(__linux__) && defined(UDP_SEGMENT)
    /* Single datagrams, udp_gso.c tests the groups. */
    udp_gso_max_size = 0;
#endif
    for (i = 0; i < sizeof (sends) / sizeof (sends[0]); i++) {
        if (sends[i].unresolved || sends[i].bind_result)
            continue;
        reset (HEV_SOCKS5_TYPE_UDP_IN_UDP);
        replies = 0;
        script (i);
        assert (backward () == sends[i].result);
        assert (call_index == call_count && delivered == sends[i].delivered);
    }

    /* An answer that was cut for lack of memory is dropped alone. */
    for (i = 0; i < 16; i++) {
        const Call call = { 15 & ~i, __builtin_popcount (15 & ~i) };

        reset (HEV_SOCKS5_TYPE_UDP_IN_UDP);
        replies = 0;
        truncated = i;
        calls = &call;
        call_count = i < 15;
        assert (backward () == 1);
        assert (call_index == call_count && delivered == call.offered);
    }

    /* After a short write the stream has lost its frames for good. */
    for (i = 0; i < 4; i++)
        total += 10 + lengths[i];
    for (send_result = -2; send_result <= (ssize_t)total; send_result++) {
        reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
        replies = 0;
        assert (backward () == (send_result == total ? 1 : -1));
        assert (stream_sends == 1 && emitted == total);
        for (i = 0, emitted = 0; i < 4; i++) {
            const unsigned char *data = sent + emitted;

            assert (data[0] == 0 && data[1] == lengths[i] && data[2] == 10);
            assert (data[3] == 1 && data[9] == 100 + i);
            assert (!memcmp (data + 10, payloads[i], lengths[i]));
            emitted += 10 + lengths[i];
        }
    }
    puts ("PASS: replies, a failed one is skipped alone, a cut stream ends");
}

/* Bad names in a stream lose only their own frame. */
static void
frame_names (void)
{
    static const Call all[] = { { 15, 4 } };
    static const char names[][7] = { "\0\0\0\0\0\0", "\1\0\0\0\0\0",
                                     "\2\0a\0\0\0", "\3a\0b\0\0" };
    size_t i;
    int j;

    reset (HEV_SOCKS5_TYPE_UDP_IN_TCP);
    calls = all;
    call_count = 1;
    for (j = 0; j < 4; j++) {
        for (i = 0; i < sizeof (names) / sizeof (names[0]); i++) {
            int len = names[i][0];

            memcpy (wire + available,
                    (unsigned char[]){ 0, 1, len + 7, 3, len }, 5);
            memcpy (wire + available + 5, names[i] + 1, len + 2);
            wire[available + len + 7] = 'x';
            available += len + 8;
        }
        available += frame (wire + available, HEV_SOCKS5_ADDR_TYPE_IPV4,
                            payloads[j], lengths[j]);
    }
    assert (forward (4) == 1 && !resolved && !binds);
    consumed = 0;
    assert (forward (20) == 1 && resolved == 4 && binds == 1);
    assert (call_index == 1 && delivered == 15);
    puts ("PASS: empty and NUL names are skipped, the frames behind them go");
}

/* The errors of single datagrams on both datagram sockets. */
static void
receive_failures (void)
{
    static const Call all[] = { { 15, 4 } };
    static const int errors[] = { ECONNREFUSED, ECONNRESET, EHOSTUNREACH,
                                  ENETUNREACH, ENETDOWN };
    size_t i;

    for (i = 0; i < sizeof (errors) / sizeof (errors[0]); i++) {
        reset (HEV_SOCKS5_TYPE_UDP_IN_UDP);
        calls = all;
        call_count = 1;
        replies = 0;
        receive_errno = errors[i];
        receive_errors = 3;
        assert (backward () == 1 && delivered == 15 && !receive_errors);

        /* No datagram behind the errors: the direction waits for the next. */
        receive_errors = 3;
        assert (backward () == 0 && !receive_errors);

        receive_errors = 100;
        assert (backward () == -1 && receive_errors > 90);
        assert (forward (4) == -1 && receive_errors > 80);
        receive_errors = 0;
    }
    puts ("PASS: errors of single datagrams end no direction, lasting ones do");
}

/*
 * Traffic without a pause does not delay the cleanup. The closed control
 * connection ends the loop after its first round.
 */
static void
busy_cleanup (void)
{
    static const Call all[] = { { 15, 4 } };
    HevSocks5UDPBuffer buffer = { 0 };
    HevSocks5UDPStage stage = { .established = 1 };
    int res_f = -2, res_b = 0, bind = 1;

    reset (HEV_SOCKS5_TYPE_UDP_IN_UDP);
    calls = all;
    call_count = 1;
    replies = 0;
    assert (udp_buffer_grow (&buffer, 48001));
    buffer.clean_ts -= UDP_BUFFER_CLEANUP_SECONDS * 1000;
    assert (udp_splice_active (self, BACK, &res_f, &res_b, &bind, &stage,
                               &buffer) == -1);
    assert (delivered == 15 && res_b == 1 && !buffer.steps);
    puts ("PASS: memory returns while traffic goes on");
}

int
main (void)
{
    int i;

    for (i = 0; i < 4; i++)
        memset (payloads[i], 'a' + i, sizeof (payloads[i]));

    receive_frames ();
    frame_headers ();
    forward_sends ();
    forward_ends ();
    backward_sends ();
    frame_names ();
    receive_failures ();
    busy_cleanup ();

    return 0;
}
