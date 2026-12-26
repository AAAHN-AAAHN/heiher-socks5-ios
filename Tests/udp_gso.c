/*
 * The encoder of replies to the client in a small task stack. Only the result of
 * the send is scripted: groups, control messages and the plain repetition of a
 * rejected group are real. Systems without UDP_SEGMENT check the plain vectors.
 */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#if defined(__linux__) && defined(NO_UDP_SEGMENT)
#include <netinet/udp.h>
#undef UDP_SEGMENT
#endif

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-system.h>

static int test_sendmmsg (int fd, void *vec, unsigned int num, int flags,
                          HevTaskIOYielder yielder, void *data);

#define hev_task_io_socket_sendmmsg test_sendmmsg
#include "hev-socks5-udp.c"
#undef hev_task_io_socket_sendmmsg
#include "hev-socks5-client-udp.h"

#if defined(__linux__) && defined(UDP_SEGMENT)
#define GSO 1
#else
#define GSO 0
#endif

static HevSocks5UDPMsg *msgs;
static unsigned char *seen;
static int calls, accepted, total;
static int first_result, first_errno, partial;

/* Every vector is header, address and payload of the next datagrams. */
static int
inspect (struct msghdr *mh, int id, int accept)
{
    int segments = mh->msg_iovlen / 3;
    size_t bytes = 0;
    int i;

    assert (segments && mh->msg_iovlen == segments * 3);
    assert (!mh->msg_name && !mh->msg_namelen);
    for (i = 0; i < segments; i++, id++) {
        struct iovec *iov = &mh->msg_iov[i * 3];

        assert (id < total && (!accept || !seen[id]));
        assert (iov[0].iov_len == 3 && !memcmp (iov[0].iov_base, "\0\0", 3));
        assert (iov[1].iov_base == msgs[id].addr && iov[1].iov_len == 7);
        assert (iov[2].iov_base == msgs[id].buf);
        assert (iov[2].iov_len == msgs[id].len);
        bytes += 10 + msgs[id].len;
        if (accept) {
            seen[id] = 1;
            accepted++;
        }
    }
#if GSO
    if (segments > 1) {
        struct cmsghdr *cm = CMSG_FIRSTHDR (mh);

        assert (segments <= 64 && bytes <= 65000);
        assert (cm->cmsg_level == SOL_UDP && cm->cmsg_type == UDP_SEGMENT);
        assert (cm->cmsg_len == CMSG_LEN (sizeof (uint16_t)));
        assert (*(uint16_t *)CMSG_DATA (cm) * (size_t)segments == bytes);
        return segments;
    }
#endif
    assert (segments == 1 && !mh->msg_control && !mh->msg_controllen);

    return segments;
}

static int
test_sendmmsg (int fd, void *vec, unsigned int num, int flags,
               HevTaskIOYielder yielder, void *data)
{
    struct mmsghdr *mvec = vec;
    int first = accepted;
    int i, id, round;

    assert (fd == 19 && num && flags == MSG_WAITALL && yielder && data);
    /* A waiting send still uses all vectors. */
    for (round = 0; round < 2; round++) {
        for (i = 0, id = first; i < num; i++)
            id += inspect (&mvec[i].msg_hdr, id, 0);
        hev_task_yield (HEV_TASK_YIELD);
    }

    if (!calls++ && first_result <= 0) {
        errno = first_errno;
        return first_result;
    }
    if (partial)
        num = 1;
    for (i = 0; i < num; i++)
        inspect (&mvec[i].msg_hdr, accepted, 1);

    return num;
}

static int
send_all (HevSocks5UDP *udp, int num, int size, int mixed)
{
    unsigned char *data = calloc (num, size + 1);
    HevSocks5Addr *addrs = calloc (num, sizeof (*addrs));
    int i, res;

    msgs = calloc (num, sizeof (*msgs));
    seen = calloc (num, 1);
    assert (data && addrs && msgs && seen);
    for (i = 0; i < num; i++) {
        hev_socks5_addr_from_ipv4 (&addrs[i], "\x7f\0\0\1", htons (1234));
        msgs[i].addr = &addrs[i];
        msgs[i].buf = data + i * (size + 1);
        msgs[i].len = size + (mixed && i % 2);
    }
    total = num;
    calls = accepted = 0;
    HEV_SOCKS5 (udp)->timeout = 1000;
    res = hev_socks5_udp_sendmmsg (udp, msgs, num);
    if (res > 0)
        assert (res == accepted);
    free (seen);
    free (msgs);
    free (addrs);
    free (data);

    return res;
}

static void
run (void *data)
{
    static const int counts[] = { 1, 2, 10, 63, 64, 65, 130, 340 };
    static const int sizes[] = { 0, 1, 1000, 32490, 32491, 48001 };
    static const int errors[] = { EINVAL, EMSGSIZE, EOPNOTSUPP, EIO };
    HevSocks5ClientUDP *client;
    HevSocks5UDP *udp;
    size_t i;

    client = hev_socks5_client_udp_new (HEV_SOCKS5_TYPE_UDP_IN_UDP);
    assert (client);
    client->fd = 19;
    udp = HEV_SOCKS5_UDP (client);

    first_result = 1;
    for (i = 0; i < sizeof (counts) / sizeof (counts[0]); i++) {
        assert (send_all (udp, counts[i], 100, 0) == counts[i] && calls == 1);
        assert (send_all (udp, counts[i], 100, 1) == counts[i] && calls == 1);
    }
    for (i = 0; i < sizeof (sizes) / sizeof (sizes[0]); i++)
        assert (send_all (udp, 2, sizes[i], 0) == 2 && calls == 1);

    /* An accepted group is not sent again, the caller continues behind it. */
    partial = 1;
    assert (send_all (udp, 130, 100, 0) == (GSO ? 64 : 1) && calls == 1);
    partial = 0;

    /* Any error of a group is answered by one plain send of the same batch. */
    first_result = -1;
    for (i = 0; i < sizeof (errors) / sizeof (errors[0]); i++) {
#if GSO
        udp_gso_max_size = 65535;
#endif
        first_errno = errors[i];
        assert (send_all (udp, 3, 100, 0) == (GSO ? 3 : -1));
        assert (calls == 1 + GSO);
    }
    /* The upstream EIO fallback permanently disables GSO after a failed group. */
#if GSO
    assert (udp_gso_max_size == 0);
    first_result = 1;
    partial = 1;
    assert (send_all (udp, 3, 100, 0) == 1 && calls == 1);
    partial = 0;
#endif
#if GSO
    udp_gso_max_size = 65535;
#endif
    first_result = -2;
    assert (send_all (udp, 3, 100, 0) == -2 && calls == 1);

    client->fd = -1;
    hev_object_unref (HEV_OBJECT (client));
}

int
main (void)
{
    HevTask *task;

    assert (!hev_task_system_init ());
    task = hev_task_new (65536);
    assert (task);
    hev_task_run (task, run, NULL);
    hev_task_system_run ();
    hev_task_system_fini ();
    printf ("PASS: %s, partial and rejected sends\n",
            GSO ? "groups of up to 64 equal datagrams" : "plain vectors");

    return 0;
}
