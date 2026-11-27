/* wininet.dll: InternetGetConnectedState.
 * BOOL InternetGetConnectedState(LPDWORD lpdwFlags, DWORD dwReserved)
 * Windows reports a LAN connection when a network interface is up. This function does the same check with
 * getifaddrs: an interface that is up and running, is not a loopback interface, and has an IPv4 or IPv6
 * address gives TRUE and INTERNET_CONNECTION_LAN. Otherwise the result is FALSE and the flags are 0.
 * When getifaddrs fails, the result is FALSE, the flags are 0 and the last error is the error of getifaddrs. */
#include "rt.h"
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <sys/socket.h>

#define INTERNET_CONNECTION_LAN 0x02u
#define ERROR_NOT_ENOUGH_MEMORY 8u
#define ERROR_GEN_FAILURE 31u

STDCALL(wininet, InternetGetConnectedState, 2) {
    uint32_t flags = ARG(0);
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) {
        int e = errno;
        rt_log("[wininet] InternetGetConnectedState: getifaddrs failed (errno %d)", e);
        if (flags) wr32(flags, 0);
        rt_set_last_error(e == ENOMEM ? ERROR_NOT_ENOUGH_MEMORY : ERROR_GEN_FAILURE);
        return 0;
    }
    int lan = 0;
    for (struct ifaddrs *i = list; i && !lan; i = i->ifa_next) {
        if (!i->ifa_addr || (i->ifa_flags & IFF_LOOPBACK)) continue;
        if ((i->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
        if (i->ifa_addr->sa_family == AF_INET || i->ifa_addr->sa_family == AF_INET6) lan = 1;
    }
    freeifaddrs(list);
    if (flags) wr32(flags, lan ? INTERNET_CONNECTION_LAN : 0);
    return lan ? 1 : 0;
}
