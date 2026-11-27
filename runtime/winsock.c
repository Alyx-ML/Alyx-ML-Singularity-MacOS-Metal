/* wsock32.dll and ws2_32.dll (WinSock 1.1 ordinals) on BSD sockets.
 *   SOCKET    0x534B0000 + table index; each entry owns one host socket descriptor
 *   sockaddr  Windows: u16 family first; BSD: u8 length, u8 family; the rest is the same for IPv4
 *   fd_set    Windows: u32 count + SOCKET[64]; translated for select()
 *   errors    WSAE* = 10000 + the BSD errno value (WinSock took the BSD numbers)
 *   hostent/servent/inet_ntoa results live in per-thread guest buffers, as WinSock specifies */
#include "handles.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#define SOCK_BASE 0x534B0000u
#define MAXSOCK 1024
#define INVALID_SOCKET 0xFFFFFFFFu
#define SOCKET_ERROR 0xFFFFFFFFu
#define WSAEINTR 10004
#define WSAEBADF 10009
#define WSAEFAULT 10014
#define WSAEINVAL 10022
#define WSAEMFILE 10024
#define WSAENOTSOCK 10038
#define WSAENOPROTOOPT 10042
#define WSAEAFNOSUPPORT 10047
#define WSAENOBUFS 10055
#define WSAHOST_NOT_FOUND 11001
#define WSATRY_AGAIN 11002
#define WSANO_RECOVERY 11003
#define WSANO_DATA 11004
#define WSANOTINITIALISED 10093

static pthread_mutex_t smu = PTHREAD_MUTEX_INITIALIZER;
static int socks[MAXSOCK];          /* host fd + 1, 0 = free */
static int started;                 /* WSAStartup count */

static uint32_t err_of(int e) {
    switch (e) {
    case EAGAIN: return 10035;   /* WSAEWOULDBLOCK (EWOULDBLOCK == EAGAIN on macOS) */
    case ENOENT: return WSAEINVAL;
    case EPIPE: return 10058;    /* WSAESHUTDOWN */
    case ENOMEM: return WSAENOBUFS;
    default: return (e > 0 && e < 100) ? 10000u + (uint32_t)e : WSAEINVAL;
    }
}
static uint32_t fail(int e) { rt_set_last_error(err_of(e)); return SOCKET_ERROR; }
static uint32_t fail_wsa(uint32_t e) { rt_set_last_error(e); return SOCKET_ERROR; }
static int fd_of(uint32_t s) {
    if (s < SOCK_BASE || s >= SOCK_BASE + MAXSOCK) return -1;
    pthread_mutex_lock(&smu); int v = socks[s - SOCK_BASE]; pthread_mutex_unlock(&smu);
    return v - 1;
}
#define FD_OR_FAIL(s) int fd = fd_of(s); if (!started) return fail_wsa(WSANOTINITIALISED); if (fd < 0) return fail_wsa(WSAENOTSOCK)
static uint32_t new_socket(int fd) {
    pthread_mutex_lock(&smu);
    for (int i = 0; i < MAXSOCK; i++)
        if (!socks[i]) { socks[i] = fd + 1; pthread_mutex_unlock(&smu); return SOCK_BASE + (uint32_t)i; }
    pthread_mutex_unlock(&smu);
    return 0;
}
static void nosigpipe(int fd) { int one = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); }

/* sockaddr: guest -> host and host -> guest (AF_INET only, as WinSock 1.1) */
static bool sa_in(uint32_t g, uint32_t len, struct sockaddr_in *h) {
    if (!g || len < 16) return false;
    if (rd16(g) != AF_INET) return false;
    memset(h, 0, sizeof *h);
    h->sin_len = sizeof *h; h->sin_family = AF_INET;
    memcpy(&h->sin_port, G(g + 2), 2);
    memcpy(&h->sin_addr, G(g + 4), 4);
    return true;
}
static bool sa_out(const struct sockaddr *sa, socklen_t sl, uint32_t g, uint32_t plen) {
    if (!g) return true;
    if (!plen || sa->sa_family != AF_INET || sl < sizeof(struct sockaddr_in)) return false;
    if ((int32_t)rd32(plen) < 16) return false;
    const struct sockaddr_in *in = (const struct sockaddr_in *)sa;
    wr16(g, AF_INET);
    memcpy(G(g + 2), &in->sin_port, 2);
    memcpy(G(g + 4), &in->sin_addr, 4);
    memset(G(g + 8), 0, 8);
    wr32(plen, 16);
    return true;
}

/* ---------------- WSAStartup / WSACleanup / errors ---------------- */
/* WSAStartup(wVersionRequested, LPWSADATA): WSADATA (32-bit) wVersion +0, wHighVersion +2,
 * szDescription[257] +4, szSystemStatus[129] +261, iMaxSockets +390, iMaxUdpDg +392, lpVendorInfo +396 */
static uint32_t wsa_startup(uint32_t ver, uint32_t data) {
    if (!data) return WSAEFAULT;
    uint8_t lo = ver & 0xFF, hi = (ver >> 8) & 0xFF;
    if (lo < 1 || (lo == 1 && hi < 1)) return 10092;   /* WSAVERNOTSUPPORTED */
    memset(G(data), 0, 400);
    uint16_t v = lo >= 2 ? 0x0202 : 0x0101;
    wr16(data, lo > 2 || (lo == 2 && hi > 2) ? 0x0202 : (uint16_t)ver);
    wr16(data + 2, v);
    gstrcpy_n(data + 4, "WinSock 2.0 on BSD sockets", 257);
    gstrcpy_n(data + 261, "Running", 129);
    wr16(data + 390, lo >= 2 ? 0 : 0x7FFF);
    wr16(data + 392, lo >= 2 ? 0 : 65467);
    pthread_mutex_lock(&smu); started++; pthread_mutex_unlock(&smu);
    return 0;
}
STDCALL_AS(wsock32, _115, "#115", 2) { return wsa_startup(ARG(0) & 0xFFFF, ARG(1)); }
STDCALL_AS(wsock32, _116, "#116", 0) {   /* WSACleanup */
    pthread_mutex_lock(&smu);
    if (!started) { pthread_mutex_unlock(&smu); return fail_wsa(WSANOTINITIALISED); }
    if (--started == 0)
        for (int i = 0; i < MAXSOCK; i++) if (socks[i]) { close(socks[i] - 1); socks[i] = 0; }
    pthread_mutex_unlock(&smu);
    return 0;
}
STDCALL_AS(wsock32, _111, "#111", 0) { return rt_get_last_error(); }        /* WSAGetLastError */
STDCALL_AS(ws2_32, _112, "#112", 1) { rt_set_last_error(ARG(0)); return 0; }  /* WSASetLastError */

/* ---------------- sockets ---------------- */
STDCALL_AS(wsock32, _23, "#23", 3) {   /* socket(af, type, protocol) */
    if (!started) return fail_wsa(WSANOTINITIALISED);
    if (ARG(0) != AF_INET) return fail_wsa(WSAEAFNOSUPPORT);
    int fd = socket(AF_INET, (int)ARG(1), (int)ARG(2));
    if (fd < 0) return fail(errno);
    nosigpipe(fd);
    uint32_t s = new_socket(fd);
    if (!s) { close(fd); return fail_wsa(WSAEMFILE); }
    return s;
}
STDCALL_AS(wsock32, _3, "#3", 1) {     /* closesocket(s) */
    uint32_t s = ARG(0);
    if (!started) return fail_wsa(WSANOTINITIALISED);
    pthread_mutex_lock(&smu);
    int fd = (s >= SOCK_BASE && s < SOCK_BASE + MAXSOCK) ? socks[s - SOCK_BASE] - 1 : -1;
    if (fd >= 0) socks[s - SOCK_BASE] = 0;
    pthread_mutex_unlock(&smu);
    if (fd < 0) return fail_wsa(WSAENOTSOCK);
    return close(fd) == 0 ? 0 : fail(errno);
}
STDCALL_AS(wsock32, _2, "#2", 3) {     /* bind(s, name, namelen) */
    FD_OR_FAIL(ARG(0));
    struct sockaddr_in a;
    if (!sa_in(ARG(1), ARG(2), &a)) return fail_wsa(ARG(1) ? WSAEAFNOSUPPORT : WSAEFAULT);
    return bind(fd, (struct sockaddr *)&a, sizeof a) == 0 ? 0 : fail(errno);
}
STDCALL_AS(wsock32, _4, "#4", 3) {     /* connect(s, name, namelen) */
    FD_OR_FAIL(ARG(0));
    struct sockaddr_in a;
    if (!sa_in(ARG(1), ARG(2), &a)) return fail_wsa(ARG(1) ? WSAEAFNOSUPPORT : WSAEFAULT);
    return connect(fd, (struct sockaddr *)&a, sizeof a) == 0 ? 0 : fail(errno);
}
STDCALL_AS(wsock32, _13, "#13", 2) {   /* listen(s, backlog) */
    FD_OR_FAIL(ARG(0));
    return listen(fd, (int)ARG(1)) == 0 ? 0 : fail(errno);
}
STDCALL_AS(wsock32, _1, "#1", 3) {     /* accept(s, addr, addrlen) */
    FD_OR_FAIL(ARG(0));
    struct sockaddr_storage ss; socklen_t sl = sizeof ss;
    int nfd = accept(fd, (struct sockaddr *)&ss, &sl);
    if (nfd < 0) return fail(errno);
    if (!sa_out((struct sockaddr *)&ss, sl, ARG(1), ARG(2))) { close(nfd); return fail_wsa(WSAEFAULT); }
    nosigpipe(nfd);
    uint32_t s = new_socket(nfd);
    if (!s) { close(nfd); return fail_wsa(WSAEMFILE); }
    return s;
}
STDCALL_AS(wsock32, _6, "#6", 3) {     /* getsockname(s, name, namelen) */
    FD_OR_FAIL(ARG(0));
    struct sockaddr_storage ss; socklen_t sl = sizeof ss;
    if (getsockname(fd, (struct sockaddr *)&ss, &sl) != 0) return fail(errno);
    return sa_out((struct sockaddr *)&ss, sl, ARG(1), ARG(2)) && ARG(1) ? 0 : fail_wsa(WSAEFAULT);
}
STDCALL_AS(ws2_32, _22, "#22", 2) {    /* shutdown(s, how): SD_RECEIVE 0, SD_SEND 1, SD_BOTH 2 = SHUT_* */
    FD_OR_FAIL(ARG(0));
    if (ARG(1) > 2) return fail_wsa(WSAEINVAL);
    return shutdown(fd, (int)ARG(1)) == 0 ? 0 : fail(errno);
}

/* ---------------- data ---------------- */
/* MSG_OOB 1, MSG_PEEK 2, MSG_DONTROUTE 4: the BSD values */
static int flags_in(uint32_t f) { return (int)(f & 7); }
static bool buf_ok(uint32_t p, uint32_t n) { return !n || (p && rt_vm_committed(p, n)); }
STDCALL_AS(wsock32, _16, "#16", 4) {   /* recv(s, buf, len, flags) */
    FD_OR_FAIL(ARG(0));
    if ((int32_t)ARG(2) < 0 || !buf_ok(ARG(1), ARG(2))) return fail_wsa(WSAEFAULT);
    ssize_t n = recv(fd, ARG(2) ? G(ARG(1)) : NULL, ARG(2), flags_in(ARG(3)));
    return n < 0 ? fail(errno) : (uint32_t)n;
}
STDCALL_AS(wsock32, _19, "#19", 4) {   /* send(s, buf, len, flags) */
    FD_OR_FAIL(ARG(0));
    if ((int32_t)ARG(2) < 0 || !buf_ok(ARG(1), ARG(2))) return fail_wsa(WSAEFAULT);
    ssize_t n = send(fd, ARG(2) ? G(ARG(1)) : NULL, ARG(2), flags_in(ARG(3)));
    return n < 0 ? fail(errno) : (uint32_t)n;
}
STDCALL_AS(wsock32, _17, "#17", 6) {   /* recvfrom(s, buf, len, flags, from, fromlen) */
    FD_OR_FAIL(ARG(0));
    if ((int32_t)ARG(2) < 0 || !buf_ok(ARG(1), ARG(2))) return fail_wsa(WSAEFAULT);
    struct sockaddr_storage ss; socklen_t sl = sizeof ss;
    ssize_t n = recvfrom(fd, ARG(2) ? G(ARG(1)) : NULL, ARG(2), flags_in(ARG(3)), (struct sockaddr *)&ss, &sl);
    if (n < 0) return fail(errno);
    if (ARG(4) && sl && !sa_out((struct sockaddr *)&ss, sl, ARG(4), ARG(5))) return fail_wsa(WSAEFAULT);
    return (uint32_t)n;
}
STDCALL_AS(wsock32, _20, "#20", 6) {   /* sendto(s, buf, len, flags, to, tolen) */
    FD_OR_FAIL(ARG(0));
    if ((int32_t)ARG(2) < 0 || !buf_ok(ARG(1), ARG(2))) return fail_wsa(WSAEFAULT);
    struct sockaddr_in a;
    ssize_t n;
    if (ARG(4)) {
        if (!sa_in(ARG(4), ARG(5), &a)) return fail_wsa(WSAEFAULT);
        n = sendto(fd, ARG(2) ? G(ARG(1)) : NULL, ARG(2), flags_in(ARG(3)), (struct sockaddr *)&a, sizeof a);
    } else n = send(fd, ARG(2) ? G(ARG(1)) : NULL, ARG(2), flags_in(ARG(3)));
    return n < 0 ? fail(errno) : (uint32_t)n;
}

/* ---------------- options ---------------- */
/* ioctlsocket(s, cmd, argp): FIONBIO 0x8004667E, FIONREAD 0x4004667F, SIOCATMARK 0x40047307 */
static uint32_t ioctl_sock(CPU *c) {
    FD_OR_FAIL(ARG(0));
    uint32_t cmd = ARG(1), p = ARG(2);
    if (!p) return fail_wsa(WSAEFAULT);
    if (cmd == 0x8004667Eu) {
        int fl = fcntl(fd, F_GETFL);
        if (fl < 0) return fail(errno);
        fl = rd32(p) ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK);
        return fcntl(fd, F_SETFL, fl) == 0 ? 0 : fail(errno);
    }
    if (cmd == 0x4004667Fu) { int n = 0; if (ioctl(fd, FIONREAD, &n) != 0) return fail(errno); wr32(p, (uint32_t)n); return 0; }
    if (cmd == 0x40047307u) { int n = 0; if (ioctl(fd, SIOCATMARK, &n) != 0) return fail(errno); wr32(p, n ? 1 : 0); return 0; }
    rt_log("[winsock] ioctlsocket(0x%08x) is not supported", cmd);
    return fail_wsa(WSAEINVAL);
}
/* ioctlsocket is #12 in wsock32.dll; ws2_32.dll numbers it #10 and has inet_ntoa at #12 */
STDCALL_AS(wsock32, _12, "#12", 3) { return ioctl_sock(c); }

/* option translation: SOL_SOCKET (0xFFFF) and IPPROTO_TCP numbers equal the BSD ones; the timeouts are
 * DWORD milliseconds on Windows and struct timeval on BSD; linger is two u16 on Windows.
 * IPPROTO_IP option numbers are the WinSock 1.1 (wsock32.h) ones. */
static int ip_opt(uint32_t o) {
    switch (o) {
    case 2: return IP_MULTICAST_IF; case 3: return IP_MULTICAST_TTL; case 4: return IP_MULTICAST_LOOP;
    case 5: return IP_ADD_MEMBERSHIP; case 6: return IP_DROP_MEMBERSHIP; case 7: return IP_TTL; case 8: return IP_TOS;
    default: return -1;
    }
}
STDCALL_AS(wsock32, _21, "#21", 5) {   /* setsockopt(s, level, optname, optval, optlen) */
    FD_OR_FAIL(ARG(0));
    uint32_t lvl = ARG(1), opt = ARG(2), v = ARG(3), n = ARG(4);
    if (!v || (int32_t)n < 0 || !rt_vm_committed(v, n)) return fail_wsa(WSAEFAULT);
    int r;
    if (lvl == 0xFFFF) {
        if (opt == SO_RCVTIMEO || opt == SO_SNDTIMEO) {
            if (n < 4) return fail_wsa(WSAEFAULT);
            uint32_t ms = rd32(v);
            struct timeval tv = { (time_t)(ms / 1000), (suseconds_t)(ms % 1000) * 1000 };
            r = setsockopt(fd, SOL_SOCKET, (int)opt, &tv, sizeof tv);
        } else if (opt == SO_LINGER) {
            if (n < 4) return fail_wsa(WSAEFAULT);
            struct linger l = { rd16(v), rd16(v + 2) };
            r = setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, sizeof l);
        } else if (opt == 0xFFFFFF7Bu) {   /* SO_DONTLINGER = ~SO_LINGER */
            struct linger l = { n >= 4 && rd32(v) ? 0 : 1, 0 };
            r = setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, sizeof l);
        } else {
            int iv = n >= 4 ? (int)rd32(v) : n >= 1 ? rd8(v) : 0;   /* BOOL options may be one byte */
            r = setsockopt(fd, SOL_SOCKET, (int)opt, &iv, sizeof iv);
        }
    } else if (lvl == IPPROTO_TCP) {
        int iv = n >= 4 ? (int)rd32(v) : n >= 1 ? rd8(v) : 0;
        r = setsockopt(fd, IPPROTO_TCP, (int)opt, &iv, sizeof iv);
    } else if (lvl == IPPROTO_IP) {
        int o = ip_opt(opt);
        if (o < 0) { rt_log("[winsock] setsockopt(IPPROTO_IP, %u) is not supported", opt); return fail_wsa(WSAENOPROTOOPT); }
        if (o == IP_ADD_MEMBERSHIP || o == IP_DROP_MEMBERSHIP) {
            if (n < 8) return fail_wsa(WSAEFAULT);
            struct ip_mreq m; memcpy(&m.imr_multiaddr, G(v), 4); memcpy(&m.imr_interface, G(v + 4), 4);
            r = setsockopt(fd, IPPROTO_IP, o, &m, sizeof m);
        } else if (o == IP_MULTICAST_IF) {
            if (n < 4) return fail_wsa(WSAEFAULT);
            struct in_addr a; memcpy(&a, G(v), 4);
            r = setsockopt(fd, IPPROTO_IP, o, &a, sizeof a);
        } else if (o == IP_MULTICAST_TTL || o == IP_MULTICAST_LOOP) {
            u_char b = (u_char)(n >= 4 ? rd32(v) : rd8(v));
            r = setsockopt(fd, IPPROTO_IP, o, &b, sizeof b);
        } else {
            int iv = n >= 4 ? (int)rd32(v) : rd8(v);
            r = setsockopt(fd, IPPROTO_IP, o, &iv, sizeof iv);
        }
    } else { rt_log("[winsock] setsockopt(level %u, %u) is not supported", lvl, opt); return fail_wsa(WSAENOPROTOOPT); }
    return r == 0 ? 0 : fail(errno);
}
STDCALL_AS(wsock32, _7, "#7", 5) {     /* getsockopt(s, level, optname, optval, optlen) */
    FD_OR_FAIL(ARG(0));
    uint32_t lvl = ARG(1), opt = ARG(2), v = ARG(3), pn = ARG(4);
    if (!v || !pn || (int32_t)rd32(pn) < 0 || !rt_vm_committed(v, rd32(pn))) return fail_wsa(WSAEFAULT);
    uint32_t cap = rd32(pn);
    if (lvl == 0xFFFF && (opt == SO_RCVTIMEO || opt == SO_SNDTIMEO)) {
        struct timeval tv; socklen_t sl = sizeof tv;
        if (getsockopt(fd, SOL_SOCKET, (int)opt, &tv, &sl) != 0) return fail(errno);
        if (cap < 4) return fail_wsa(WSAEFAULT);
        wr32(v, (uint32_t)(tv.tv_sec * 1000 + tv.tv_usec / 1000)); wr32(pn, 4);
        return 0;
    }
    if (lvl == 0xFFFF && opt == SO_LINGER) {
        struct linger l; socklen_t sl = sizeof l;
        if (getsockopt(fd, SOL_SOCKET, SO_LINGER, &l, &sl) != 0) return fail(errno);
        if (cap < 4) return fail_wsa(WSAEFAULT);
        wr16(v, (uint16_t)l.l_onoff); wr16(v + 2, (uint16_t)l.l_linger); wr32(pn, 4);
        return 0;
    }
    int hl = (int)lvl, ho = (int)opt;
    if (lvl == IPPROTO_IP) { ho = ip_opt(opt); if (ho < 0) return fail_wsa(WSAENOPROTOOPT); }
    else if (lvl == 0xFFFF) hl = SOL_SOCKET;
    else if (lvl != IPPROTO_TCP) return fail_wsa(WSAENOPROTOOPT);
    int iv = 0; socklen_t sl = sizeof iv;
    if (getsockopt(fd, hl, ho, &iv, &sl) != 0) return fail(errno);
    if (lvl == 0xFFFF && opt == SO_ERROR) iv = iv ? (int)err_of(iv) : 0;
    if (cap < 4) { if (cap < 1) return fail_wsa(WSAEFAULT); wr8(v, (uint8_t)iv); wr32(pn, 1); return 0; }
    wr32(v, (uint32_t)iv); wr32(pn, 4);
    return 0;
}

/* ---------------- select ---------------- */
/* fd_set: fd_count +0, fd_array[64] +4. select(nfds, readfds, writefds, exceptfds, timeout) */
#define FDSET_MAX 64
STDCALL_AS(wsock32, _18, "#18", 5) {
    if (!started) return fail_wsa(WSANOTINITIALISED);
    uint32_t sets[3] = { ARG(1), ARG(2), ARG(3) }, to = ARG(4);
    struct pollfd pf[3 * FDSET_MAX]; uint32_t ps[3 * FDSET_MAX]; int pk[3 * FDSET_MAX];
    int np = 0;
    for (int k = 0; k < 3; k++) {
        if (!sets[k]) continue;
        uint32_t n = rd32(sets[k]);
        if (n > FDSET_MAX) return fail_wsa(WSAEINVAL);
        for (uint32_t i = 0; i < n; i++) {
            uint32_t s = rd32(sets[k] + 4 + 4 * i);
            int fd = fd_of(s);
            if (fd < 0) return fail_wsa(WSAENOTSOCK);
            pf[np] = (struct pollfd){ fd, (short)(k == 0 ? POLLIN : k == 1 ? POLLOUT : POLLPRI), 0 };
            ps[np] = s; pk[np] = k; np++;
        }
    }
    if (!np) return fail_wsa(WSAEINVAL);   /* WinSock: all three sets empty is an error */
    int ms = -1;
    if (to) {
        int64_t sec = (int32_t)rd32(to), usec = (int32_t)rd32(to + 4);
        if (sec < 0 || usec < 0) return fail_wsa(WSAEINVAL);
        int64_t t = sec * 1000 + (usec + 999) / 1000;
        ms = t > 0x7FFFFFFF ? 0x7FFFFFFF : (int)t;
    }
    int r;
    do r = poll(pf, (nfds_t)np, ms); while (r < 0 && errno == EINTR);
    if (r < 0) return fail(errno);
    /* rewrite the sets with the ready sockets */
    uint32_t cnt[3] = { 0, 0, 0 }, total = 0;
    for (int i = 0; i < np; i++) {
        short want = pf[i].events, got = pf[i].revents;
        bool ready = pk[i] == 0 ? (got & (POLLIN | POLLHUP | POLLERR)) != 0
                   : pk[i] == 1 ? (got & (POLLOUT | POLLHUP | POLLERR)) != 0
                   : (got & want) != 0;
        if (ready) { wr32(sets[pk[i]] + 4 + 4 * cnt[pk[i]], ps[i]); cnt[pk[i]]++; total++; }
    }
    for (int k = 0; k < 3; k++) if (sets[k]) wr32(sets[k], cnt[k]);
    return total;
}
/* __WSAFDIsSet(s, fd_set*) */
STDCALL_AS(ws2_32, _151, "#151", 2) {
    uint32_t s = ARG(0), set = ARG(1);
    if (!set) return 0;
    uint32_t n = rd32(set);
    if (n > FDSET_MAX) n = FDSET_MAX;
    for (uint32_t i = 0; i < n; i++) if (rd32(set + 4 + 4 * i) == s) return 1;
    return 0;
}

/* ---------------- byte order and addresses ---------------- */
STDCALL_AS(wsock32, _8, "#8", 1) { return htonl(ARG(0)); }
STDCALL_AS(wsock32, _14, "#14", 1) { return ntohl(ARG(0)); }
STDCALL_AS(wsock32, _9, "#9", 1) { return htons((uint16_t)ARG(0)); }
STDCALL_AS(wsock32, _15, "#15", 1) { return ntohs((uint16_t)ARG(0)); }
STDCALL_AS(wsock32, _10, "#10", 1) {   /* inet_addr(cp): INADDR_NONE on error */
    char *s = gstrdup_host(ARG(0));
    if (!s) return 0xFFFFFFFFu;
    in_addr_t a = inet_addr(s);
    free(s);
    return (uint32_t)a;
}

/* per-thread result buffers (one hostent, one servent, one inet_ntoa string per thread, as on Windows) */
typedef struct { uint32_t host, serv, ntoa; } TBuf;
static __thread TBuf tb;
#define HOSTBUF 2048u
static pthread_key_t tb_key;
static pthread_once_t tb_once = PTHREAD_ONCE_INIT;
static void tb_free(void *p) { TBuf *t = p; gfree(t->host); gfree(t->serv); gfree(t->ntoa); t->host = t->serv = t->ntoa = 0; }
static void tb_key_init(void) { if (pthread_key_create(&tb_key, tb_free) != 0) rt_fatal("cannot create the WinSock thread key"); }
static uint32_t thread_buf(uint32_t *slot, uint32_t size) {
    if (!*slot) {
        pthread_once(&tb_once, tb_key_init);
        *slot = gcalloc(size);
        if (*slot && pthread_setspecific(tb_key, &tb) != 0) { gfree(*slot); *slot = 0; }   /* frees the buffers when the thread ends */
    }
    return *slot;
}
static uint32_t ntoa(CPU *c) {   /* inet_ntoa(in) */
    uint32_t b = thread_buf(&tb.ntoa, 16);
    if (!b) return 0;
    struct in_addr a = { ARG(0) };
    char s[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &a, s, sizeof s)) return 0;
    gstrcpy_n(b, s, 16);
    return b;
}
STDCALL_AS(wsock32, _11, "#11", 1) { return ntoa(c); }
STDCALL_AS(ws2_32, _12, "#12", 1) { return ntoa(c); }
static uint32_t h_err(int e) {
    switch (e) { case HOST_NOT_FOUND: return WSAHOST_NOT_FOUND; case TRY_AGAIN: return WSATRY_AGAIN; case NO_RECOVERY: return WSANO_RECOVERY; default: return WSANO_DATA; }
}
/* hostent (32-bit): h_name +0, h_aliases +4, h_addrtype +8 (u16), h_length +10 (u16), h_addr_list +12 */
static uint32_t put_hostent(const char *name, char **aliases, char **addrs) {
    uint32_t b = thread_buf(&tb.host, HOSTBUF);
    if (!b) { rt_set_last_error(WSAENOBUFS); return 0; }
    int na = 0, nd = 0;
    while (aliases && aliases[na] && na < 16) na++;
    while (addrs && addrs[nd] && nd < 32) nd++;
    uint32_t p = b + 16, alias_arr = p; p += 4u * (uint32_t)(na + 1);
    uint32_t addr_arr = p; p += 4u * (uint32_t)(nd + 1);
    uint32_t end = b + HOSTBUF;
    for (int i = 0; i < nd; i++) { if (p + 4 > end) break; memcpy(G(p), addrs[i], 4); wr32(addr_arr + 4u * (uint32_t)i, p); p += 4; }
    wr32(addr_arr + 4u * (uint32_t)nd, 0);
    size_t L = strlen(name) + 1;
    if (p + L > end) L = end - p;
    uint32_t pname = p; gstrcpy_n(p, name, (uint32_t)L); p += (uint32_t)L;
    int ka = 0;
    for (int i = 0; i < na; i++) {
        size_t l = strlen(aliases[i]) + 1;
        if (p + l > end) break;
        gstrcpy_n(p, aliases[i], (uint32_t)l); wr32(alias_arr + 4u * (uint32_t)ka++, p); p += (uint32_t)l;
    }
    wr32(alias_arr + 4u * (uint32_t)ka, 0);
    wr32(b, pname); wr32(b + 4, alias_arr); wr16(b + 8, AF_INET); wr16(b + 10, 4); wr32(b + 12, addr_arr);
    return b;
}
static pthread_mutex_t resolver_mu = PTHREAD_MUTEX_INITIALIZER;   /* gethostbyname/addr use static storage */
STDCALL_AS(wsock32, _52, "#52", 1) {   /* gethostbyname(name) */
    if (!started) { rt_set_last_error(WSANOTINITIALISED); return 0; }
    char *n = gstrdup_host(ARG(0));
    if (!n) { rt_set_last_error(WSAEFAULT); return 0; }
    pthread_mutex_lock(&resolver_mu);
    struct hostent *h = gethostbyname(n);
    uint32_t r = 0;
    if (!h || h->h_addrtype != AF_INET) rt_set_last_error(h ? WSANO_DATA : h_err(h_errno));
    else r = put_hostent(h->h_name, h->h_aliases, h->h_addr_list);
    pthread_mutex_unlock(&resolver_mu);
    free(n);
    return r;
}
static uint32_t host_by_addr(CPU *c) {   /* gethostbyaddr(addr, len, type) */
    if (!started) { rt_set_last_error(WSANOTINITIALISED); return 0; }
    if (!ARG(0) || ARG(1) != 4 || ARG(2) != AF_INET) { rt_set_last_error(WSAEFAULT); return 0; }
    uint8_t a[4]; memcpy(a, G(ARG(0)), 4);
    pthread_mutex_lock(&resolver_mu);
    struct hostent *h = gethostbyaddr(a, 4, AF_INET);
    uint32_t r = h ? put_hostent(h->h_name, h->h_aliases, h->h_addr_list) : 0;
    if (!h) rt_set_last_error(h_err(h_errno));
    pthread_mutex_unlock(&resolver_mu);
    return r;
}
STDCALL_AS(wsock32, _51, "#51", 3) { return host_by_addr(c); }
STDCALL_AS(ws2_32, _51, "#51", 3) { return host_by_addr(c); }
STDCALL_AS(wsock32, _57, "#57", 2) {   /* gethostname(name, namelen) */
    if (!started) return fail_wsa(WSANOTINITIALISED);
    char h[256];
    if (gethostname(h, sizeof h) != 0) return fail(errno);
    h[sizeof h - 1] = 0;
    if (!ARG(0) || strlen(h) + 1 > ARG(1)) return fail_wsa(WSAEFAULT);
    gstrcpy_n(ARG(0), h, ARG(1));
    return 0;
}
/* servent (32-bit): s_name +0, s_aliases +4, s_port +8 (u16, network order), s_proto +12 */
static uint32_t put_servent(struct servent *s) {
    uint32_t b = thread_buf(&tb.serv, 512);
    if (!b) { rt_set_last_error(WSAENOBUFS); return 0; }
    uint32_t p = b + 20;
    wr32(b + 16, 0);   /* empty alias list */
    wr32(b + 4, b + 16);
    wr32(b, p); p += gstrcpy_n(p, s->s_name, 200) + 1;
    wr16(b + 8, (uint16_t)s->s_port);
    wr32(b + 12, p); gstrcpy_n(p, s->s_proto, 64);
    return b;
}
STDCALL_AS(ws2_32, _55, "#55", 2) {    /* getservbyname(name, proto) */
    char *n = gstrdup_host(ARG(0)), *p = gstrdup_host(ARG(1));
    pthread_mutex_lock(&resolver_mu);
    struct servent *s = n ? getservbyname(n, p) : NULL;
    uint32_t r = s ? put_servent(s) : 0;
    pthread_mutex_unlock(&resolver_mu);
    if (!s) rt_set_last_error(WSANO_DATA);
    free(n); free(p);
    return r;
}
STDCALL_AS(ws2_32, _56, "#56", 2) {    /* getservbyport(port, proto) */
    char *p = gstrdup_host(ARG(1));
    pthread_mutex_lock(&resolver_mu);
    struct servent *s = getservbyport((int)(ARG(0) & 0xFFFF), p);
    uint32_t r = s ? put_servent(s) : 0;
    pthread_mutex_unlock(&resolver_mu);
    if (!s) rt_set_last_error(WSANO_DATA);
    free(p);
    return r;
}
