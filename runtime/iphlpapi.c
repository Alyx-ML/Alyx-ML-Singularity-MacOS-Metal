/* iphlpapi.dll: GetAdaptersInfo from the Mac's network interfaces (getifaddrs) and the IPv4 routing table.
 * IP_ADAPTER_INFO (32-bit, 64-bit time_t; the game passes 648 bytes = one adapter):
 *   Next +0, ComboIndex +4, AdapterName[260] +8, Description[132] +268, AddressLength +400, Address[8] +404,
 *   Index +412, Type +416, DhcpEnabled +420, CurrentIpAddress +424, IpAddressList +428, GatewayList +468,
 *   DhcpServer +508, HaveWins +548, PrimaryWinsServer +552, SecondaryWinsServer +592, LeaseObtained +632,
 *   LeaseExpires +640
 * IP_ADDR_STRING (40 bytes): Next +0, IpAddress[16] +4, IpMask[16] +20, Context +36
 * Limit: DhcpEnabled is 0 and DhcpServer is empty, because the DHCP state is not read. */
#include "handles.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <net/route.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>

#define INFO_SIZE 648u
#define MAXAD 16

typedef struct { char name[IFNAMSIZ]; uint8_t mac[6]; int has_mac; uint32_t index; struct in_addr ip, mask; int has_ip; struct in_addr gw; int has_gw; } Ad;

/* default IPv4 gateway per interface index, from the routing table */
static void gateways(Ad *ads, int n) {
    int mib[6] = { CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY };
    size_t len = 0;
    if (sysctl(mib, 6, NULL, &len, NULL, 0) != 0 || !len) return;
    if (len > (16u << 20)) return;
    char *buf = malloc(len);
    if (!buf) return;
    if (sysctl(mib, 6, buf, &len, NULL, 0) != 0) { free(buf); return; }
    for (char *p = buf; p + sizeof(struct rt_msghdr) <= buf + len; ) {
        struct rt_msghdr *rtm = (struct rt_msghdr *)p;
        if (rtm->rtm_msglen < sizeof *rtm || p + rtm->rtm_msglen > buf + len) break;
        struct sockaddr *sa = (struct sockaddr *)(rtm + 1);
        struct sockaddr *dst = NULL, *gw = NULL, *mask = NULL;
        char *end = p + rtm->rtm_msglen;
        for (int i = 0; i < RTAX_MAX && (char *)sa < end; i++) {
            if (!(rtm->rtm_addrs & (1 << i))) continue;
            if (i == RTAX_DST) dst = sa; else if (i == RTAX_GATEWAY) gw = sa; else if (i == RTAX_NETMASK) mask = sa;
            size_t sl = sa->sa_len ? (size_t)((sa->sa_len + 3) & ~3) : sizeof(uint32_t);
            sa = (struct sockaddr *)((char *)sa + sl);
        }
        bool def = dst && dst->sa_family == AF_INET && ((struct sockaddr_in *)dst)->sin_addr.s_addr == 0 &&
                   (!mask || mask->sa_len == 0 || ((struct sockaddr_in *)mask)->sin_addr.s_addr == 0);
        if (def && gw && gw->sa_family == AF_INET)
            for (int k = 0; k < n; k++)
                if (ads[k].index == rtm->rtm_index && !ads[k].has_gw) { ads[k].gw = ((struct sockaddr_in *)gw)->sin_addr; ads[k].has_gw = 1; }
        p += rtm->rtm_msglen;
    }
    free(buf);
}
static void put_addr(uint32_t a, struct in_addr ip, struct in_addr mask, bool has) {
    memset(G(a), 0, 40);
    char s[INET_ADDRSTRLEN];
    if (has && inet_ntop(AF_INET, &ip, s, sizeof s)) gstrcpy_n(a + 4, s, 16);
    else gstrcpy_n(a + 4, "0.0.0.0", 16);
    if (has && inet_ntop(AF_INET, &mask, s, sizeof s)) gstrcpy_n(a + 20, s, 16);
    else gstrcpy_n(a + 20, "0.0.0.0", 16);
}

/* GetAdaptersInfo(pAdapterInfo, pOutBufLen): adapters with a hardware address and an IPv4 address */
STDCALL(iphlpapi, GetAdaptersInfo, 2) {
    uint32_t out = ARG(0), pn = ARG(1);
    if (!pn) return ERROR_INVALID_PARAMETER;
    struct ifaddrs *ifa;
    if (getifaddrs(&ifa) != 0) return 31;   /* ERROR_GEN_FAILURE */
    Ad ads[MAXAD]; int n = 0;
    memset(ads, 0, sizeof ads);
    for (struct ifaddrs *i = ifa; i; i = i->ifa_next) {
        if (!i->ifa_addr || (i->ifa_flags & IFF_LOOPBACK) || !(i->ifa_flags & IFF_UP)) continue;
        int k;
        for (k = 0; k < n; k++) if (!strcmp(ads[k].name, i->ifa_name)) break;
        if (k == n) { if (n == MAXAD) continue; snprintf(ads[n].name, IFNAMSIZ, "%s", i->ifa_name); ads[n].index = if_nametoindex(i->ifa_name); n++; }
        if (i->ifa_addr->sa_family == AF_LINK) {
            struct sockaddr_dl *dl = (struct sockaddr_dl *)i->ifa_addr;
            if (dl->sdl_alen == 6 && (dl->sdl_type == IFT_ETHER)) { memcpy(ads[k].mac, LLADDR(dl), 6); ads[k].has_mac = 1; }
        } else if (i->ifa_addr->sa_family == AF_INET && !ads[k].has_ip) {
            ads[k].ip = ((struct sockaddr_in *)i->ifa_addr)->sin_addr;
            if (i->ifa_netmask) ads[k].mask = ((struct sockaddr_in *)i->ifa_netmask)->sin_addr;
            ads[k].has_ip = 1;
        }
    }
    freeifaddrs(ifa);
    int m = 0;
    for (int k = 0; k < n; k++) if (ads[k].has_mac && ads[k].has_ip) ads[m++] = ads[k];
    if (!m) return 232;   /* ERROR_NO_DATA */
    gateways(ads, m);
    uint32_t need = INFO_SIZE * (uint32_t)m, cap = rd32(pn);
    if (!out || cap < need) { wr32(pn, need); return 111; }   /* ERROR_BUFFER_OVERFLOW */
    for (int k = 0; k < m; k++) {
        uint32_t a = out + INFO_SIZE * (uint32_t)k;
        memset(G(a), 0, INFO_SIZE);
        wr32(a, k + 1 < m ? a + INFO_SIZE : 0);
        wr32(a + 4, ads[k].index);
        gstrcpy_n(a + 8, ads[k].name, 260);
        gstrcpy_n(a + 268, ads[k].name, 132);
        wr32(a + 400, 6);
        memcpy(G(a + 404), ads[k].mac, 6);
        wr32(a + 412, ads[k].index);
        wr32(a + 416, 6);   /* MIB_IF_TYPE_ETHERNET */
        put_addr(a + 428, ads[k].ip, ads[k].mask, true);
        struct in_addr z = { 0 };
        put_addr(a + 468, ads[k].gw, z, ads[k].has_gw);
        put_addr(a + 508, z, z, false);
        put_addr(a + 552, z, z, false);
        put_addr(a + 592, z, z, false);
    }
    wr32(pn, need);
    return 0;
}
