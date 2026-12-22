/*
 * deepai_link_shim.c — glibc LD_PRELOAD shim for DeepAI Code on Termux/Android
 *
 * Android denies hard-link creation (link(2)/linkat(2) return EACCES) even in
 * writable, owner-only directories. DeepAI Code saves its server environment
 * ID (and a few other files) atomically by writing a temp file and hard-linking
 * it into place. The first launch then dies with:
 *
 *   ServerEnvironmentIdPersistenceError: Server environment ID write failed ...
 *   EACCES: permission denied, link '.../userdata/.environment-id-xxxx/identity'
 *     -> '.../userdata/environment-id'
 *
 * This shim intercepts link() and linkat(). It calls the real function first
 * and, when the kernel denies the link (EACCES/EPERM/ENOSYS/EOPNOTSUPP/ENOTSUP/
 * EXDEV), falls back to an exclusive-create copy (O_CREAT|O_EXCL). That keeps
 * the upstream no-clobber semantics: an existing destination still fails with
 * EEXIST. The source file mode is preserved.
 *
 * Android also denies netlink-based interface enumeration, so getifaddrs()
 * fails with EACCES and os.networkInterfaces() throws:
 *
 *   SystemError: A system error occurred: uv_interface_addresses returned
 *   Unknown system error 13
 *
 * This shim intercepts getifaddrs() too and returns a loopback-only list
 * (127.0.0.1 and ::1) when the real call fails.
 *
 * The shim is compiled against Termux's glibc headers with -nostdlib, so it
 * has no DT_NEEDED entries and resolves libc symbols from the main glibc
 * executable at load time. It must NOT leak into bionic child processes
 * (bash, sh, login, ...): the constructor unsets LD_PRELOAD before any child
 * is spawned.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

__attribute__((constructor)) static void deepai_shim_init(void) {
    /* Do not leak the glibc shim into bionic children (bash, sh, login, ...). */
    unsetenv("LD_PRELOAD");
}

static int copy_file(const char *src, const char *dst) {
    struct stat st;
    if (stat(src, &st) != 0) return -1;
    if (!S_ISREG(st.st_mode)) {
        errno = EPERM;
        return -1;
    }
    mode_t mode = st.st_mode & 07777;

    int in = open(src, O_RDONLY | O_CLOEXEC);
    if (in < 0) return -1;

    int out = open(dst, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode);
    if (out < 0) {
        int e = errno;
        close(in);
        errno = e;
        return -1;
    }

    char buf[65536];
    ssize_t r;
    int e = 0;
    while ((r = read(in, buf, sizeof buf)) > 0) {
        ssize_t off = 0;
        while (off < r) {
            ssize_t w = write(out, buf + off, r - off);
            if (w < 0) {
                e = errno;
                goto fail;
            }
            off += w;
        }
    }
    if (r < 0) {
        e = errno;
        goto fail;
    }

    fchmod(out, mode);
    if (close(out) != 0) {
        e = errno;
        close(in);
        unlink(dst);
        errno = e;
        return -1;
    }
    close(in);
    return 0;

fail:
    close(in);
    close(out);
    unlink(dst);
    errno = e;
    return -1;
}

static int denied(int e) {
    return e == EACCES || e == EPERM || e == ENOSYS || e == EOPNOTSUPP || e == ENOTSUP || e == EXDEV;
}

int link(const char *src, const char *dst) {
    static int (*real)(const char *, const char *) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "link");
    if (real && real(src, dst) == 0) return 0;
    if (real && !denied(errno)) return -1;
    return copy_file(src, dst);
}

/* ---- getifaddrs fallback ------------------------------------------------- */

#define FAKE_IFADDRS_MAX 8
static struct ifaddrs *fake_heads[FAKE_IFADDRS_MAX];
static int fake_head_count;

static struct sockaddr_in *make_in4(uint32_t addr) {
    struct sockaddr_in *sa = calloc(1, sizeof *sa);
    if (sa) {
        sa->sin_family = AF_INET;
        sa->sin_addr.s_addr = htonl(addr);
    }
    return sa;
}

static struct sockaddr_in6 *make_in6_loopback(void) {
    struct sockaddr_in6 *sa = calloc(1, sizeof *sa);
    if (sa) {
        sa->sin6_family = AF_INET6;
        sa->sin6_addr = in6addr_loopback;
    }
    return sa;
}

static void free_fake(struct ifaddrs *head) {
    while (head) {
        struct ifaddrs *next = head->ifa_next;
        free(head->ifa_name);
        free(head->ifa_addr);
        free(head->ifa_netmask);
        free(head);
        head = next;
    }
}

static struct ifaddrs *make_fake_ifaddrs(void) {
    struct ifaddrs *lo4 = calloc(1, sizeof *lo4);
    struct ifaddrs *lo6 = calloc(1, sizeof *lo6);
    if (!lo4 || !lo6) goto fail;

    lo4->ifa_name = strdup("lo");
    lo4->ifa_flags = IFF_UP | IFF_LOOPBACK | IFF_RUNNING;
    lo4->ifa_addr = (struct sockaddr *)make_in4(0x7f000001u);
    lo4->ifa_netmask = (struct sockaddr *)make_in4(0xff000000u);
    lo6->ifa_name = strdup("lo");
    lo6->ifa_flags = IFF_UP | IFF_LOOPBACK | IFF_RUNNING;
    lo6->ifa_addr = (struct sockaddr *)make_in6_loopback();
    lo6->ifa_netmask = (struct sockaddr *)make_in6_loopback();
    if (!lo4->ifa_name || !lo4->ifa_addr || !lo4->ifa_netmask ||
        !lo6->ifa_name || !lo6->ifa_addr || !lo6->ifa_netmask)
        goto fail;

    lo4->ifa_next = lo6;
    return lo4;

fail:
    free_fake(lo4);
    free_fake(lo6);
    errno = ENOMEM;
    return NULL;
}

int getifaddrs(struct ifaddrs **ifap) {
    static int (*real)(struct ifaddrs **) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "getifaddrs");
    if (real && real(ifap) == 0) return 0;

    struct ifaddrs *head = make_fake_ifaddrs();
    if (!head) return -1;
    if (fake_head_count < FAKE_IFADDRS_MAX)
        fake_heads[fake_head_count++] = head;
    *ifap = head;
    return 0;
}

void freeifaddrs(struct ifaddrs *ifa) {
    for (int i = 0; i < fake_head_count; i++) {
        if (fake_heads[i] == ifa) {
            fake_heads[i] = fake_heads[--fake_head_count];
            free_fake(ifa);
            return;
        }
    }
    static void (*real)(struct ifaddrs *) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "freeifaddrs");
    if (real) real(ifa);
}

int linkat(int olddirfd, const char *src, int newdirfd, const char *dst, int flags) {
    static int (*real)(int, const char *, int, const char *, int) = NULL;
    if (!real) real = dlsym(RTLD_NEXT, "linkat");
    if (real && real(olddirfd, src, newdirfd, dst, flags) == 0) return 0;
    if (real && !denied(errno)) return -1;

    if (olddirfd == AT_FDCWD && newdirfd == AT_FDCWD) return copy_file(src, dst);

    char sp[4096], dp[4096], base[4000], fd[64];
    if (olddirfd == AT_FDCWD) {
        snprintf(sp, sizeof sp, "%s", src);
    } else {
        snprintf(fd, sizeof fd, "/proc/self/fd/%d", olddirfd);
        ssize_t n = readlink(fd, base, sizeof base - 1);
        if (n < 0) return -1;
        base[n] = 0;
        snprintf(sp, sizeof sp, "%s/%s", base, src);
    }
    if (newdirfd == AT_FDCWD) {
        snprintf(dp, sizeof dp, "%s", dst);
    } else {
        snprintf(fd, sizeof fd, "/proc/self/fd/%d", newdirfd);
        ssize_t n = readlink(fd, base, sizeof base - 1);
        if (n < 0) return -1;
        base[n] = 0;
        snprintf(dp, sizeof dp, "%s/%s", base, dst);
    }
    return copy_file(sp, dp);
}
