/*
 * block_input_dev.so v2 — LD_PRELOAD shim that blocks open() of specific
 * input devices, so a process (e.g. a Luanti client) only sees the pads
 * you allow. Gives each client exactly one gamepad.
 *
 * Env:
 *   BLOCK_INPUT_NAMES=Flydigi:GameSir   colon-separated, case-insensitive
 *                                       substrings; matched against the
 *                                       sysfs name of /dev/input/eventN|jsN
 *   BLOCK_INPUT_DEVS=/dev/input/js0     exact device paths (colon-sep)
 *
 * Name-based matching survives reconnects (event/js numbers change).
 *
 * Build: gcc -shared -fPIC -O2 -o block_input_dev.so block_input_dev.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

static int (*real_open)(const char *, int, ...);
static int (*real_open64)(const char *, int, ...);
static int (*real_openat)(int, const char *, int, ...);
static FILE *(*real_fopen)(const char *, const char *);
static int resolved = 0;

static void init_real(void)
{
    if (resolved)
        return;
    resolved = 1;
    real_open   = dlsym(RTLD_NEXT, "open");
    real_open64 = dlsym(RTLD_NEXT, "open64");
    real_openat = dlsym(RTLD_NEXT, "openat");
    real_fopen  = dlsym(RTLD_NEXT, "fopen");
}

/* exact path list match */
static int path_in_list(const char *list, const char *path)
{
    size_t len = strlen(path);
    const char *p = list;
    while (*p) {
        size_t el = strcspn(p, ":");
        if (el == len && strncmp(p, path, len) == 0)
            return 1;
        p += el;
        if (*p == ':')
            p++;
    }
    return 0;
}

/* case-insensitive substring match against colon-separated name list */
static int name_in_list(const char *list, const char *name)
{
    const char *p = list;
    while (*p) {
        size_t el = strcspn(p, ":");
        if (el > 0 && el < sizeof(char[128])) {
            char needle[128];
            strncpy(needle, p, el);
            needle[el] = '\0';
            if (strcasestr(name, needle))
                return 1;
        }
        p += el;
        if (*p == ':')
            p++;
    }
    return 0;
}

/* Resolve the sysfs name of an input device node.
 * - /dev/input/eventN, /dev/input/jsN: symlink to .../inputX/{eventN,jsN};
 *   the parent dir has "name".
 * - /dev/hidrawN: read /sys/class/hidraw/hidrawN/device/uevent and extract
 *   the HID_NAME= line (SDL's hidraw backend opens these nodes directly). */
static void input_device_name(const char *path, char *out, size_t outsz)
{
    const char *base = strrchr(path, '/');
    char sysp[256], dirp[512], namep[640], line[512];
    FILE *f;

    out[0] = '\0';
    if (!base)
        return;
    base++;
    if (strncmp(base, "hidraw", 6) == 0) {
        snprintf(namep, sizeof namep, "/sys/class/hidraw/%s/device/uevent", base);
        f = real_fopen ? real_fopen(namep, "r") : NULL;
        if (!f)
            return;
        while (fgets(line, sizeof line, f)) {
            if (!strncmp(line, "HID_NAME=", 9)) {
                size_t l = strlen(line + 9);
                if (l && line[l + 8] == '\n')
                    line[l + 8] = '\0';
                snprintf(out, outsz, "%s", line + 9);
                break;
            }
        }
        fclose(f);
        return;
    }
    if (strncmp(base, "event", 5) != 0 && strncmp(base, "js", 2) != 0)
        return;
    snprintf(sysp, sizeof sysp, "/sys/class/input/%s", base);
    if (!realpath(sysp, dirp))
        return;
    {
        char *slash = strrchr(dirp, '/');
        if (!slash)
            return;
        *slash = '\0';
    }
    snprintf(namep, sizeof namep, "%s/name", dirp);
    f = real_fopen ? real_fopen(namep, "r") : NULL;
    if (f) {
        if (fgets(out, (int)outsz - 1, f)) {
            size_t l = strlen(out);
            if (l && out[l - 1] == '\n')
                out[l - 1] = '\0';
        }
        fclose(f);
    }
}

static int blocked_path(const char *path)
{
    const char *devs, *names;
    char nm[128];
    static int dbg = -1;

    if (!path)
        return 0;
    if (dbg < 0)
        dbg = getenv("BLOCK_INPUT_DEBUG") ? 1 : 0;
    devs = getenv("BLOCK_INPUT_DEVS");
    if (devs && *devs && path_in_list(devs, path)) {
        if (dbg)
            fprintf(stderr, "[block] BLOCKED(path) %s\n", path);
        return 1;
    }
    if (!strncmp(path, "/dev/input/", 11) || !strncmp(path, "/dev/hidraw", 11)) {
        names = getenv("BLOCK_INPUT_NAMES");
        if (names && *names) {
            input_device_name(path, nm, sizeof nm);
            if (dbg)
                fprintf(stderr, "[block] check %s -> sysfs name '%s'\n", path, nm);
            if (nm[0] && name_in_list(names, nm)) {
                if (dbg)
                    fprintf(stderr, "[block] BLOCKED(name) %s\n", path);
                return 1;
            }
        }
    }
    return 0;
}

int open(const char *path, int flags, ...)
{
    init_real();
    if (blocked_path(path)) { errno = EPERM; return -1; }
    if (flags & O_CREAT) {
        mode_t m;
        va_list ap;
        va_start(ap, flags);
        m = va_arg(ap, mode_t);
        va_end(ap);
        return real_open(path, flags, m);
    }
    return real_open(path, flags);
}

int open64(const char *path, int flags, ...)
{
    init_real();
    if (blocked_path(path)) { errno = EPERM; return -1; }
    if (flags & O_CREAT) {
        mode_t m;
        va_list ap;
        va_start(ap, flags);
        m = va_arg(ap, mode_t);
        va_end(ap);
        return real_open64(path, flags, m);
    }
    return real_open64(path, flags);
}

int openat(int dirfd, const char *path, int flags, ...)
{
    init_real();
    if (blocked_path(path)) { errno = EPERM; return -1; }
    if (flags & O_CREAT) {
        mode_t m;
        va_list ap;
        va_start(ap, flags);
        m = va_arg(ap, mode_t);
        va_end(ap);
        return real_openat(dirfd, path, flags, m);
    }
    return real_openat(dirfd, path, flags);
}

FILE *fopen(const char *path, const char *mode)
{
    init_real();
    if (blocked_path(path)) { errno = EPERM; return NULL; }
    return real_fopen(path, mode);
}