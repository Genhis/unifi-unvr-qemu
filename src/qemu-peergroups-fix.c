/*
 * Workarounds for running arm64 UniFi OS under qemu-user (x86-64 host).
 * Loaded into every process via /etc/ld.so.preload.
 *
 * 1. getsockopt(SO_PEERGROUPS)
 *    qemu-user does not translate SO_PEERGROUPS: it passes a 4-byte buffer to
 *    the host kernel whatever size the program asked for, and never reports
 *    back the size the kernel needs. systemd retries on ERANGE expecting the
 *    size to be updated, so PID 1 spins forever as soon as a client with more
 *    than one group connects to /run/systemd/private. Here SO_PEERGROUPS fails
 *    with ENOPROTOOPT, as on kernels before 4.13; systemd and dbus fall back.
 *
 * 2. sysconf(_SC_LEVEL1_DCACHE_LINESIZE)
 *    Under qemu this reports 32 bytes; real ARMv8 cores report 64. nginx
 *    sizes its hash buckets from it, and UniFi's generated config then fails
 *    with "could not build map_hash". Values below 64 are raised to 64.
 *
 * Everything else is passed through unchanged. Harmless on real hardware.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <sys/socket.h>
#include <unistd.h>

#ifndef SO_PEERGROUPS
#define SO_PEERGROUPS 59
#endif

typedef int (*getsockopt_fn)(int, int, int, void *, socklen_t *);
typedef long (*sysconf_fn)(int);

int getsockopt(int fd, int level, int optname, void *optval, socklen_t *optlen)
{
    static getsockopt_fn real;

    if (level == SOL_SOCKET && optname == SO_PEERGROUPS) {
        errno = ENOPROTOOPT;
        return -1;
    }
    if (!real) {
        real = (getsockopt_fn) dlsym(RTLD_NEXT, "getsockopt");
        if (!real) {
            errno = ENOSYS;
            return -1;
        }
    }
    return real(fd, level, optname, optval, optlen);
}

long sysconf(int name)
{
    static sysconf_fn real;
    long value;

    if (!real) {
        real = (sysconf_fn) dlsym(RTLD_NEXT, "sysconf");
        if (!real) {
            errno = ENOSYS;
            return -1;
        }
    }
    value = real(name);
    if (name == _SC_LEVEL1_DCACHE_LINESIZE && value < 64)
        value = 64;
    return value;
}
