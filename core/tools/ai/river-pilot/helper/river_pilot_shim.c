/*
 * river_pilot_shim.c — Termux/Android compatibility shim for River Pilot's
 * glibc Linux build.
 *
 * Android's SELinux policy denies app processes the NETLINK_ROUTE socket that
 * glibc's getifaddrs() uses. netdev/netwatch in River Pilot therefore sees no
 * network interfaces, no usable IPv4 address, and Iroh never connects to its
 * relays, leaving phone pairing stuck at "Connecting to localhost…".
 *
 * This shim overrides getifaddrs() with a small synthetic list: loopback plus
 * the machine's current preferred IPv4 (and IPv6, if routable) address found
 * by connecting a UDP socket and reading getsockname(). No netlink needed.
 *
 * It is compiled against Termux's glibc with -nostdlib, so it has no
 * DT_NEEDED entries and resolves libc symbols from the main executable.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

static char *copy_name(const char *s) {
    size_t n = strlen(s) + 1;
    char *p = malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static struct sockaddr *copy_v4(const struct sockaddr_in *src) {
    struct sockaddr_in *dst = calloc(1, sizeof(*dst));
    if (!dst) return NULL;
    memcpy(dst, src, sizeof(*dst));
    return (struct sockaddr *)dst;
}

static struct sockaddr *copy_v6(const struct sockaddr_in6 *src) {
    struct sockaddr_in6 *dst = calloc(1, sizeof(*dst));
    if (!dst) return NULL;
    memcpy(dst, src, sizeof(*dst));
    return (struct sockaddr *)dst;
}

static struct ifaddrs *make_entry(const char *name, unsigned int flags,
                                  struct sockaddr *addr, struct sockaddr *mask) {
    struct ifaddrs *ifa = calloc(1, sizeof(*ifa));
    if (!ifa) {
        free(addr);
        free(mask);
        return NULL;
    }
    ifa->ifa_name = copy_name(name);
    if (!ifa->ifa_name) {
        free(addr);
        free(mask);
        free(ifa);
        return NULL;
    }
    ifa->ifa_flags = flags;
    ifa->ifa_addr = addr;
    ifa->ifa_netmask = mask;
    ifa->ifa_ifu.ifu_broadaddr = NULL;
    ifa->ifa_data = NULL;
    return ifa;
}

static int preferred_v4(struct in_addr *out) {
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return 0;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(53);
    dst.sin_addr.s_addr = htonl(0x08080808u); /* 8.8.8.8 */
    struct sockaddr_in local;
    socklen_t len = sizeof(local);
    memset(&local, 0, sizeof(local));
    int ok = 0;
    if (connect(fd, (struct sockaddr *)&dst, sizeof(dst)) == 0 &&
        getsockname(fd, (struct sockaddr *)&local, &len) == 0 &&
        local.sin_family == AF_INET &&
        local.sin_addr.s_addr != 0 &&
        (ntohl(local.sin_addr.s_addr) >> 24) != 127) {
        *out = local.sin_addr;
        ok = 1;
    }
    close(fd);
    return ok;
}

static int preferred_v6(struct in6_addr *out) {
    int fd = socket(AF_INET6, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return 0;
    struct sockaddr_in6 dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin6_family = AF_INET6;
    dst.sin6_port = htons(53);
    /* 2001:4860:4860::8888 */
    dst.sin6_addr.s6_addr[0] = 0x20;
    dst.sin6_addr.s6_addr[1] = 0x01;
    dst.sin6_addr.s6_addr[2] = 0x48;
    dst.sin6_addr.s6_addr[3] = 0x60;
    dst.sin6_addr.s6_addr[4] = 0x48;
    dst.sin6_addr.s6_addr[5] = 0x60;
    dst.sin6_addr.s6_addr[15] = 0x88;
    struct sockaddr_in6 local;
    socklen_t len = sizeof(local);
    memset(&local, 0, sizeof(local));
    int ok = 0;
    if (connect(fd, (struct sockaddr *)&dst, sizeof(dst)) == 0 &&
        getsockname(fd, (struct sockaddr *)&local, &len) == 0 &&
        local.sin6_family == AF_INET6 &&
        !IN6_IS_ADDR_UNSPECIFIED(&local.sin6_addr) &&
        !IN6_IS_ADDR_LOOPBACK(&local.sin6_addr)) {
        *out = local.sin6_addr;
        ok = 1;
    }
    close(fd);
    return ok;
}

static struct ifaddrs *synth_list(void) {
    struct ifaddrs *head = NULL;
    struct ifaddrs **tail = &head;

    {
        struct sockaddr_in a, m;
        memset(&a, 0, sizeof(a));
        memset(&m, 0, sizeof(m));
        a.sin_family = AF_INET;
        a.sin_addr.s_addr = htonl(0x7f000001u);
        m.sin_family = AF_INET;
        m.sin_addr.s_addr = htonl(0xff000000u);
        struct ifaddrs *ifa = make_entry("lo", IFF_UP | IFF_LOOPBACK | IFF_RUNNING,
                                         copy_v4(&a), copy_v4(&m));
        if (ifa) {
            *tail = ifa;
            tail = &ifa->ifa_next;
        }
    }

    struct in_addr v4;
    if (preferred_v4(&v4)) {
        struct sockaddr_in a, m;
        memset(&a, 0, sizeof(a));
        memset(&m, 0, sizeof(m));
        a.sin_family = AF_INET;
        a.sin_addr = v4;
        m.sin_family = AF_INET;
        m.sin_addr.s_addr = htonl(0xffffff00u); /* /24 */
        struct ifaddrs *ifa = make_entry("wlan0", IFF_UP | IFF_RUNNING,
                                         copy_v4(&a), copy_v4(&m));
        if (ifa) {
            *tail = ifa;
            tail = &ifa->ifa_next;
        }
    }

    struct in6_addr v6;
    if (preferred_v6(&v6)) {
        struct sockaddr_in6 a, m;
        memset(&a, 0, sizeof(a));
        memset(&m, 0, sizeof(m));
        a.sin6_family = AF_INET6;
        a.sin6_addr = v6;
        m.sin6_family = AF_INET6;
        for (int i = 0; i < 8; i++) m.sin6_addr.s6_addr[i] = 0xff;
        struct ifaddrs *ifa = make_entry("wlan0", IFF_UP | IFF_RUNNING,
                                         copy_v6(&a), copy_v6(&m));
        if (ifa) {
            *tail = ifa;
            tail = &ifa->ifa_next;
        }
    }

    return head;
}

/* glibc is not chrooted to Termux's prefix, so "\/etc/resolv.conf" does not
 * exist on Android. Rust's system DNS reader opens that exact path; redirect
 * it to Termux's resolver file so Iroh's DNS resolver has its nameservers. */
static const char *map_path(const char *path) {
    static const char resolv[] = "/etc/resolv.conf";
    static const char termux_resolv[] = "/data/data/com.termux/files/usr/etc/resolv.conf";
    if (path && strcmp(path, resolv) == 0 && access(termux_resolv, R_OK) == 0)
        return termux_resolv;
    return path;
}

static int open_mode(int flags, va_list ap) {
    if (flags & (O_CREAT | O_TMPFILE)) return va_arg(ap, int);
    return 0;
}

int open(const char *path, int flags, ...) {
    static int (*real)(const char *, int, ...) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "open");
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)open_mode(flags, ap);
        va_end(ap);
    }
    return real(map_path(path), flags, mode);
}

int open64(const char *path, int flags, ...) {
    static int (*real)(const char *, int, ...) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "open64");
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)open_mode(flags, ap);
        va_end(ap);
    }
    return real(map_path(path), flags, mode);
}

int openat(int dirfd, const char *path, int flags, ...) {
    static int (*real)(int, const char *, int, ...) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "openat");
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)open_mode(flags, ap);
        va_end(ap);
    }
    return real(dirfd, map_path(path), flags, mode);
}

int openat64(int dirfd, const char *path, int flags, ...) {
    static int (*real)(int, const char *, int, ...) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "openat64");
    mode_t mode = 0;
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_list ap;
        va_start(ap, flags);
        mode = (mode_t)open_mode(flags, ap);
        va_end(ap);
    }
    return real(dirfd, map_path(path), flags, mode);
}

int getifaddrs(struct ifaddrs **ifap) {
    if (!ifap) return -1;
    *ifap = synth_list();
    return *ifap ? 0 : -1;
}

void freeifaddrs(struct ifaddrs *ifa) {
    while (ifa) {
        struct ifaddrs *next = ifa->ifa_next;
        free(ifa->ifa_name);
        free(ifa->ifa_addr);
        free(ifa->ifa_netmask);
        free(ifa);
        ifa = next;
    }
}
