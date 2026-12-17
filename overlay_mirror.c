/* Zero-copy GPU-to-GPU Wayland OVERLAY output mirror daemon for Umbriel.
 * Single-file pure C11, zero external headers, zero -lm/-pthread dependencies.
 * Compile: cc -O2 -Wall -Wextra -o ~/.local/bin/umbriel-mirror overlay_mirror.c -ldl
 */
#define _GNU_SOURCE

#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define DRM_XR24          0x34325258U
#define DRM_AR24          0x34325241U
#define GBM_USE_SCANOUT   1U
#define GBM_USE_RENDERING 16U
#define MOD_INVALID       ((1ULL << 56) - 1ULL)

#define N_BUFS            3
#define MAX_OUTPUTS       32
#define MAX_TARGETS       16
#define MAX_SHM_FMTS      64
#define MAX_DMABUF_FMTS   64
#define MAX_MODS_PER_FMT  64
#define MAX_PLANES        4
#define MAX_NAME_LEN      128
#define MAX_ISOLATED      32
#define MAX_FOREIGN_LAYERS 64

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static void sleep_ms(int ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

/* ---------- Aspect-Ratio Fit / Letterbox Geometry ---------- */

typedef struct {
    int ox, oy, fw, fh;
    bool direct;
} FitRect;

static FitRect fit_rect(int sw, int sh, uint32_t xf, int tw, int th) {
    int ew = (xf & 1U) ? sh : sw;
    int eh = (xf & 1U) ? sw : sh;
    if (ew < 1) ew = 1;
    if (eh < 1) eh = 1;
    if (tw < 1) tw = 1;
    if (th < 1) th = 1;
    double sr = (double)ew / (double)eh;
    double tr = (double)tw / (double)th;
    double diff = sr - tr;
    if (diff < 0.0) diff = -diff;
    if (diff < 0.005) {
        return (FitRect){ 0, 0, tw, th, true };
    }
    int fw, fh;
    if (sr > tr) {
        fw = tw;
        fh = (int)((double)tw / sr + 0.5);
        if (fh < 1) fh = 1;
        if (fh > th) fh = th;
    } else {
        fh = th;
        fw = (int)((double)th * sr + 0.5);
        if (fw < 1) fw = 1;
        if (fw > tw) fw = tw;
    }
    return (FitRect){ (tw - fw) / 2, (th - fh) / 2, fw, fh, false };
}

/* ---------- Raw Wayland Wire Client (AF_UNIX + SCM_RIGHTS) ---------- */

typedef void (*WlHandler)(void *ctx, void *obj, uint32_t oid, uint32_t op,
                          const uint8_t *data, uint32_t len);

typedef struct {
    WlHandler fn;
    void *obj;
    bool used;
} WlSlot;

typedef struct {
    int fd;
    bool dead;
    uint32_t next_id;
    WlSlot *slots;
    uint32_t slot_cap;
    uint32_t *free_ids;
    uint32_t free_len;
    uint32_t free_cap;
    uint8_t *rx_buf;
    size_t rx_len;
    size_t rx_cap;
    void *ctx;
} WlConn;

static inline uint32_t rd_u32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static inline uint64_t rd_u64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

static inline void wr_u32(uint8_t *p, uint32_t v) {
    memcpy(p, &v, 4);
}

static inline void wr_i32(uint8_t *p, int32_t v) {
    memcpy(p, &v, 4);
}

static size_t wl_pack_str(uint8_t *dst, size_t cap, const char *s) {
    size_t slen = strlen(s) + 1;
    size_t padded = (slen + 3U) & ~3U;
    if (4 + padded > cap) return 0;
    wr_u32(dst, (uint32_t)slen);
    memcpy(dst + 4, s, slen);
    if (padded > slen) memset(dst + 4 + slen, 0, padded - slen);
    return 4 + padded;
}

static bool wl_ensure_slot(WlConn *wl, uint32_t oid) {
    if (oid < wl->slot_cap) return true;
    uint32_t ncap = wl->slot_cap ? wl->slot_cap : 64;
    while (ncap <= oid) {
        if (ncap > (1U << 24)) return false;
        ncap *= 2;
    }
    WlSlot *ns = realloc(wl->slots, (size_t)ncap * sizeof(*ns));
    if (!ns) return false;
    memset(ns + wl->slot_cap, 0, (size_t)(ncap - wl->slot_cap) * sizeof(*ns));
    wl->slots = ns;
    wl->slot_cap = ncap;
    return true;
}

static uint32_t wl_new_id(WlConn *wl, WlHandler fn, void *obj) {
    uint32_t oid;
    if (wl->free_len > 0) {
        oid = wl->free_ids[--wl->free_len];
    } else {
        oid = wl->next_id++;
    }
    if (!wl_ensure_slot(wl, oid)) {
        wl->dead = true;
        return 0;
    }
    wl->slots[oid].fn = fn;
    wl->slots[oid].obj = obj;
    wl->slots[oid].used = true;
    return oid;
}

static void wl_clear_handler(WlConn *wl, uint32_t oid) {
    if (oid < wl->slot_cap) {
        wl->slots[oid].fn = NULL;
        wl->slots[oid].obj = NULL;
    }
}

static void wl_on_display(void *ctx, void *obj, uint32_t oid, uint32_t op,
                          const uint8_t *data, uint32_t len) {
    (void)ctx;
    (void)oid;
    WlConn *wl = (WlConn *)obj;
    if (op == 0 && len >= 12) {
        uint32_t err_oid = rd_u32(data);
        uint32_t code = rd_u32(data + 4);
        uint32_t slen = rd_u32(data + 8);
        const char *msg = "";
        char buf[256];
        if (slen > 0 && slen <= len - 12) {
            size_t copy = slen - 1;
            if (copy >= sizeof(buf)) copy = sizeof(buf) - 1;
            memcpy(buf, data + 12, copy);
            buf[copy] = '\0';
            msg = buf;
        }
        fprintf(stderr, "Wayland protocol error obj=%u code=%u: %s\n", err_oid, code, msg);
        wl->dead = true;
    } else if (op == 1 && len >= 4) {
        uint32_t del_oid = rd_u32(data);
        if (del_oid >= 2 && del_oid < wl->slot_cap && wl->slots[del_oid].used) {
            wl->slots[del_oid].fn = NULL;
            wl->slots[del_oid].obj = NULL;
            wl->slots[del_oid].used = false;
            if (wl->free_len == wl->free_cap) {
                uint32_t ncap = wl->free_cap ? wl->free_cap * 2 : 64;
                uint32_t *nf = realloc(wl->free_ids, (size_t)ncap * sizeof(*nf));
                if (nf) {
                    wl->free_ids = nf;
                    wl->free_cap = ncap;
                }
            }
            if (wl->free_len < wl->free_cap) {
                wl->free_ids[wl->free_len++] = del_oid;
            }
        }
    }
}

static bool wl_connect(WlConn *wl, void *ctx) {
    memset(wl, 0, sizeof(*wl));
    wl->fd = -1;
    wl->next_id = 2;
    wl->ctx = ctx;

    const char *disp = getenv("WAYLAND_DISPLAY");
    if (!disp || !disp[0]) disp = "wayland-0";
    const char *rt = getenv("XDG_RUNTIME_DIR");

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    int n;
    if (disp[0] == '/') {
        n = snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", disp);
    } else {
        if (!rt || !rt[0]) return false;
        n = snprintf(addr.sun_path, sizeof(addr.sun_path), "%s/%s", rt, disp);
    }
    if (n <= 0 || (size_t)n >= sizeof(addr.sun_path)) return false;

    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return false;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return false;
    }
    wl->fd = fd;
    if (!wl_ensure_slot(wl, 63)) {
        close(fd);
        wl->fd = -1;
        return false;
    }
    wl->slots[1].fn = wl_on_display;
    wl->slots[1].obj = wl;
    wl->slots[1].used = true;
    return true;
}

static void wl_close(WlConn *wl) {
    if (wl->fd >= 0) {
        close(wl->fd);
        wl->fd = -1;
    }
    free(wl->slots);
    free(wl->free_ids);
    free(wl->rx_buf);
    memset(wl, 0, sizeof(*wl));
    wl->fd = -1;
}

static bool wl_send(WlConn *wl, uint32_t oid, uint16_t op,
                    const void *payload, size_t payload_len,
                    const int *fds, size_t nfds) {
    if (wl->dead || wl->fd < 0) return false;
    uint8_t stack_buf[512];
    size_t total = 8 + payload_len;
    if (total > 0xFFFFU) return false;
    uint8_t *buf = total <= sizeof(stack_buf) ? stack_buf : malloc(total);
    if (!buf) {
        wl->dead = true;
        return false;
    }
    wr_u32(buf, oid);
    wr_u32(buf + 4, ((uint32_t)total << 16) | (uint32_t)op);
    if (payload_len > 0) memcpy(buf + 8, payload, payload_len);

    union {
        struct cmsghdr align;
        uint8_t raw[CMSG_SPACE(sizeof(int) * 8)];
    } cbuf;

    size_t off = 0;
    bool send_fds = (nfds > 0 && nfds <= 8);
    while (off < total) {
        struct iovec iov = { .iov_base = buf + off, .iov_len = total - off };
        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        if (send_fds) {
            memset(cbuf.raw, 0, sizeof(cbuf.raw));
            msg.msg_control = cbuf.raw;
            msg.msg_controllen = CMSG_SPACE(sizeof(int) * nfds);
            struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
            cm->cmsg_level = SOL_SOCKET;
            cm->cmsg_type = SCM_RIGHTS;
            cm->cmsg_len = CMSG_LEN(sizeof(int) * nfds);
            memcpy(CMSG_DATA(cm), fds, sizeof(int) * nfds);
        }
        ssize_t sent = sendmsg(wl->fd, &msg, MSG_NOSIGNAL);
        if (sent > 0) {
            off += (size_t)sent;
            send_fds = false;
        } else if (sent < 0 && errno == EINTR) {
            if (g_stop) break;
        } else if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd = { .fd = wl->fd, .events = POLLOUT };
            int pr = poll(&pfd, 1, 1000);
            if (pr <= 0) {
                if (pr < 0 && errno == EINTR && !g_stop) continue;
                wl->dead = true;
                break;
            }
        } else {
            wl->dead = true;
            break;
        }
    }
    if (buf != stack_buf) free(buf);
    return off == total && !wl->dead;
}

static bool wl_send_empty(WlConn *wl, uint32_t oid, uint16_t op) {
    return wl_send(wl, oid, op, NULL, 0, NULL, 0);
}

static bool wl_send_u32(WlConn *wl, uint32_t oid, uint16_t op, uint32_t a) {
    uint8_t p[4];
    wr_u32(p, a);
    return wl_send(wl, oid, op, p, sizeof(p), NULL, 0);
}

static bool wl_send_2u32(WlConn *wl, uint32_t oid, uint16_t op, uint32_t a, uint32_t b) {
    uint8_t p[8];
    wr_u32(p, a);
    wr_u32(p + 4, b);
    return wl_send(wl, oid, op, p, sizeof(p), NULL, 0);
}

static bool wl_send_3u32(WlConn *wl, uint32_t oid, uint16_t op, uint32_t a, uint32_t b, uint32_t c) {
    uint8_t p[12];
    wr_u32(p, a);
    wr_u32(p + 4, b);
    wr_u32(p + 8, c);
    return wl_send(wl, oid, op, p, sizeof(p), NULL, 0);
}

static bool wl_send_4i32(WlConn *wl, uint32_t oid, uint16_t op, int32_t a, int32_t b, int32_t c, int32_t d) {
    uint8_t p[16];
    wr_i32(p, a);
    wr_i32(p + 4, b);
    wr_i32(p + 8, c);
    wr_i32(p + 12, d);
    return wl_send(wl, oid, op, p, sizeof(p), NULL, 0);
}

static void wl_read_events(WlConn *wl) {
    uint8_t tmp[16384];
    union {
        struct cmsghdr align;
        uint8_t raw[CMSG_SPACE(sizeof(int) * 64)];
    } cbuf;

    for (;;) {
        struct iovec iov = { .iov_base = tmp, .iov_len = sizeof(tmp) };
        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf.raw;
        msg.msg_controllen = sizeof(cbuf.raw);

        ssize_t n = recvmsg(wl->fd, &msg, MSG_CMSG_CLOEXEC);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            wl->dead = true;
            break;
        }
        if (n == 0) {
            wl->dead = true;
            break;
        }
        for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm; cm = CMSG_NXTHDR(&msg, cm)) {
            if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
                size_t nf = (cm->cmsg_len - CMSG_LEN(0)) / sizeof(int);
                int fds[64];
                if (nf > 64) nf = 64;
                memcpy(fds, CMSG_DATA(cm), nf * sizeof(int));
                for (size_t i = 0; i < nf; i++) close(fds[i]);
            }
        }
        if (wl->rx_len + (size_t)n > wl->rx_cap) {
            size_t ncap = wl->rx_cap ? wl->rx_cap * 2 : 32768;
            while (ncap < wl->rx_len + (size_t)n) ncap *= 2;
            uint8_t *nb = realloc(wl->rx_buf, ncap);
            if (!nb) {
                wl->dead = true;
                return;
            }
            wl->rx_buf = nb;
            wl->rx_cap = ncap;
        }
        memcpy(wl->rx_buf + wl->rx_len, tmp, (size_t)n);
        wl->rx_len += (size_t)n;
    }

    size_t pos = 0;
    while (wl->rx_len - pos >= 8) {
        uint32_t oid = rd_u32(wl->rx_buf + pos);
        uint32_t hdr = rd_u32(wl->rx_buf + pos + 4);
        uint32_t sz = hdr >> 16;
        uint32_t op = hdr & 0xFFFFU;
        if (sz < 8) {
            wl->dead = true;
            break;
        }
        if (wl->rx_len - pos < sz) break;
        const uint8_t *payload = wl->rx_buf + pos + 8;
        pos += sz;
        if (oid < wl->slot_cap && wl->slots[oid].fn) {
            WlHandler fn = wl->slots[oid].fn;
            void *obj = wl->slots[oid].obj;
            fn(wl->ctx, obj, oid, op, payload, sz - 8);
        }
    }
    if (pos > 0) {
        size_t rem = wl->rx_len - pos;
        if (rem > 0) memmove(wl->rx_buf, wl->rx_buf + pos, rem);
        wl->rx_len = rem;
    }
}

static void on_sync_done(void *ctx, void *obj, uint32_t oid, uint32_t op,
                         const uint8_t *data, uint32_t len) {
    (void)ctx;
    (void)oid;
    (void)op;
    (void)data;
    (void)len;
    *(bool *)obj = true;
}

static void wl_roundtrip(WlConn *wl) {
    bool done = false;
    uint32_t cb = wl_new_id(wl, on_sync_done, &done);
    if (!cb) return;
    wl_send_u32(wl, 1, 0, cb);
    while (!done && !wl->dead && !g_stop) {
        struct pollfd pfd = { .fd = wl->fd, .events = POLLIN };
        int pr = poll(&pfd, 1, 2000);
        if (pr < 0 && errno == EINTR) continue;
        if (pr == 0) break;
        wl_read_events(wl);
    }
    wl_clear_handler(wl, cb);
}

/* ---------- Dynamic libgbm.so.1 Zero-Copy DMA-BUF Helper ---------- */

typedef void *(*fn_gbm_create_device)(int fd);
typedef void (*fn_gbm_device_destroy)(void *dev);
typedef void *(*fn_gbm_bo_create)(void *dev, uint32_t w, uint32_t h, uint32_t fmt, uint32_t flags);
typedef void *(*fn_gbm_bo_create_with_modifiers2)(void *dev, uint32_t w, uint32_t h, uint32_t fmt,
                                                  const uint64_t *mods, unsigned int count, uint32_t flags);
typedef void (*fn_gbm_bo_destroy)(void *bo);
typedef int (*fn_gbm_bo_get_plane_count)(void *bo);
typedef int (*fn_gbm_bo_get_fd)(void *bo);
typedef int (*fn_gbm_bo_get_fd_for_plane)(void *bo, int plane);
typedef uint32_t (*fn_gbm_bo_get_stride)(void *bo);
typedef uint32_t (*fn_gbm_bo_get_stride_for_plane)(void *bo, int plane);
typedef uint32_t (*fn_gbm_bo_get_offset)(void *bo, int plane);
typedef uint64_t (*fn_gbm_bo_get_modifier)(void *bo);

typedef struct {
    void *dl;
    int fd;
    void *dev;
    uint64_t dev_t_val;
    fn_gbm_create_device create_device;
    fn_gbm_device_destroy device_destroy;
    fn_gbm_bo_create bo_create;
    fn_gbm_bo_create_with_modifiers2 bo_create_with_modifiers2;
    fn_gbm_bo_destroy bo_destroy;
    fn_gbm_bo_get_plane_count bo_get_plane_count;
    fn_gbm_bo_get_fd bo_get_fd;
    fn_gbm_bo_get_fd_for_plane bo_get_fd_for_plane;
    fn_gbm_bo_get_stride bo_get_stride;
    fn_gbm_bo_get_stride_for_plane bo_get_stride_for_plane;
    fn_gbm_bo_get_offset bo_get_offset;
    fn_gbm_bo_get_modifier bo_get_modifier;
} GbmHelper;

typedef struct {
    int fd;
    uint32_t offset;
    uint32_t stride;
} GbmPlane;

static bool load_sym(void *dl, const char *name, void *dst_fn_ptr) {
    void *sym = dlsym(dl, name);
    memcpy(dst_fn_ptr, &sym, sizeof(sym));
    return sym != NULL;
}

static int open_drm_node(uint64_t target_dev) {
    static const char *const prefixes[] = { "/dev/dri/renderD", "/dev/dri/card" };
    char path[64];
    for (size_t p = 0; p < 2; p++) {
        for (int i = 0; i < 256; i++) {
            snprintf(path, sizeof(path), "%s%d", prefixes[p], i);
            struct stat st;
            if (stat(path, &st) == 0 && (uint64_t)st.st_rdev == target_dev) {
                int fd = open(path, O_RDWR | O_CLOEXEC);
                if (fd >= 0) return fd;
            }
        }
    }
    return -1;
}

static void gbm_close(GbmHelper *g) {
    if (g->dev && g->device_destroy) g->device_destroy(g->dev);
    if (g->fd >= 0) close(g->fd);
    if (g->dl) dlclose(g->dl);
    memset(g, 0, sizeof(*g));
    g->fd = -1;
}

static bool gbm_init(GbmHelper *g, uint64_t dev_t_val) {
    memset(g, 0, sizeof(*g));
    g->fd = -1;
    g->dl = dlopen("libgbm.so.1", RTLD_LAZY);
    if (!g->dl) return false;

    bool ok = load_sym(g->dl, "gbm_create_device", &g->create_device)
           && load_sym(g->dl, "gbm_device_destroy", &g->device_destroy)
           && load_sym(g->dl, "gbm_bo_create", &g->bo_create)
           && load_sym(g->dl, "gbm_bo_destroy", &g->bo_destroy)
           && load_sym(g->dl, "gbm_bo_get_plane_count", &g->bo_get_plane_count)
           && load_sym(g->dl, "gbm_bo_get_offset", &g->bo_get_offset)
           && load_sym(g->dl, "gbm_bo_get_modifier", &g->bo_get_modifier);
    load_sym(g->dl, "gbm_bo_create_with_modifiers2", &g->bo_create_with_modifiers2);
    load_sym(g->dl, "gbm_bo_get_fd", &g->bo_get_fd);
    load_sym(g->dl, "gbm_bo_get_fd_for_plane", &g->bo_get_fd_for_plane);
    load_sym(g->dl, "gbm_bo_get_stride", &g->bo_get_stride);
    load_sym(g->dl, "gbm_bo_get_stride_for_plane", &g->bo_get_stride_for_plane);

    if (!ok || (!g->bo_get_fd_for_plane && !g->bo_get_fd) ||
        (!g->bo_get_stride_for_plane && !g->bo_get_stride)) {
        gbm_close(g);
        return false;
    }

    g->fd = open_drm_node(dev_t_val);
    if (g->fd < 0) {
        gbm_close(g);
        return false;
    }
    g->dev = g->create_device(g->fd);
    if (!g->dev) {
        gbm_close(g);
        return false;
    }
    g->dev_t_val = dev_t_val;
    return true;
}

static bool gbm_alloc(GbmHelper *g, uint32_t w, uint32_t h, uint32_t fmt,
                      const uint64_t *mods, size_t nmods,
                      void **out_bo, uint64_t *out_mod,
                      GbmPlane planes[MAX_PLANES], int *out_nplanes) {
    void *bo = NULL;
    uint64_t valid[MAX_MODS_PER_FMT];
    size_t nvalid = 0;
    for (size_t i = 0; i < nmods && nvalid < MAX_MODS_PER_FMT; i++) {
        if (mods[i] != MOD_INVALID) valid[nvalid++] = mods[i];
    }

    const uint32_t flag_tries[2] = { GBM_USE_RENDERING | GBM_USE_SCANOUT, GBM_USE_RENDERING };
    if (nvalid > 0 && g->bo_create_with_modifiers2) {
        for (int t = 0; t < 2 && !bo; t++) {
            bo = g->bo_create_with_modifiers2(g->dev, w, h, fmt, valid, (unsigned int)nvalid, flag_tries[t]);
        }
    }
    if (!bo) {
        for (int t = 0; t < 2 && !bo; t++) {
            bo = g->bo_create(g->dev, w, h, fmt, flag_tries[t]);
        }
    }
    if (!bo) return false;

    int np = g->bo_get_plane_count(bo);
    if (np < 1) np = 1;
    if (np > MAX_PLANES) {
        g->bo_destroy(bo);
        return false;
    }
    uint64_t mod = g->bo_get_modifier(bo);
    for (int i = 0; i < np; i++) {
        int pfd = g->bo_get_fd_for_plane ? g->bo_get_fd_for_plane(bo, i) : g->bo_get_fd(bo);
        if (pfd < 0) {
            for (int j = 0; j < i; j++) close(planes[j].fd);
            g->bo_destroy(bo);
            return false;
        }
        planes[i].fd = pfd;
        planes[i].offset = g->bo_get_offset(bo, i);
        planes[i].stride = g->bo_get_stride_for_plane ? g->bo_get_stride_for_plane(bo, i)
                                                      : g->bo_get_stride(bo);
    }
    *out_bo = bo;
    *out_mod = mod;
    *out_nplanes = np;
    return true;
}

/* ---------- Subprocess Runner & State File Helpers ---------- */

static int run_umbriel(char *const argv[], char *out_buf, size_t out_cap) {
    int pfd[2] = { -1, -1 };
    if (out_buf && out_cap > 0) {
        out_buf[0] = '\0';
        if (pipe2(pfd, O_NONBLOCK | O_CLOEXEC) < 0) return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        if (pfd[0] >= 0) { close(pfd[0]); close(pfd[1]); }
        return -1;
    }
    if (pid == 0) {
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (pfd[1] < 0) dup2(devnull, STDOUT_FILENO);
            if (devnull > 2) close(devnull);
        }
        if (pfd[1] >= 0) {
            dup2(pfd[1], STDOUT_FILENO);
            close(pfd[0]);
            close(pfd[1]);
        }
        execvp("umbriel", argv);
        _exit(127);
    }

    if (pfd[1] >= 0) close(pfd[1]);

    uint64_t deadline = monotonic_ms() + 2000ULL;
    size_t used = 0;
    if (pfd[0] >= 0) {
        for (;;) {
            uint64_t now = monotonic_ms();
            if (now >= deadline) break;
            struct pollfd pf = { .fd = pfd[0], .events = POLLIN };
            int pr = poll(&pf, 1, (int)(deadline - now));
            if (pr < 0 && errno == EINTR) continue;
            if (pr <= 0) break;
            char chunk[4096];
            ssize_t r = read(pfd[0], chunk, sizeof(chunk));
            if (r > 0) {
                if (used + 1 < out_cap) {
                    size_t cp = (size_t)r;
                    if (cp > out_cap - 1 - used) cp = out_cap - 1 - used;
                    memcpy(out_buf + used, chunk, cp);
                    used += cp;
                    out_buf[used] = '\0';
                }
            } else if (r == 0) {
                break;
            } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                break;
            }
        }
        close(pfd[0]);
    }

    int status = 0;
    for (;;) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) break;
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (monotonic_ms() >= deadline) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            return -1;
        }
        sleep_ms(5);
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static void umbriel_unset_pos(const char *name) {
    char key[MAX_NAME_LEN + 32];
    snprintf(key, sizeof(key), "output.%.127s.position", name);
    char *argv[] = { "umbriel", "config", "unset", key, NULL };
    run_umbriel(argv, NULL, 0);
}

static void umbriel_set_pos(const char *name, int x, int y) {
    char key[MAX_NAME_LEN + 32];
    char val[64];
    snprintf(key, sizeof(key), "output.%.127s.position", name);
    snprintf(val, sizeof(val), "[%d, %d]", x, y);
    char *argv[] = { "umbriel", "config", "set", key, val, NULL };
    run_umbriel(argv, NULL, 0);
}

static bool mkdir_p_parent(const char *filepath) {
    char buf[PATH_MAX];
    snprintf(buf, sizeof(buf), "%s", filepath);
    char *slash = strrchr(buf, '/');
    if (!slash || slash == buf) return true;
    *slash = '\0';
    for (char *p = buf + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(buf, 0755);
            *p = '/';
        }
    }
    return mkdir(buf, 0755) == 0 || errno == EEXIST;
}

typedef struct {
    pid_t pid;
    char source[MAX_NAME_LEN];
    char targets[MAX_TARGETS][MAX_NAME_LEN];
    int n_targets;
} MirrorState;

static bool read_state(const char *path, MirrorState *st) {
    memset(st, 0, sizeof(*st));
    FILE *f = fopen(path, "r");
    if (!f) return false;
    char line[2048];
    size_t n = fread(line, 1, sizeof(line) - 1, f);
    fclose(f);
    line[n] = '\0';
    while (n > 0 && (line[n - 1] == '\n' || line[n - 1] == '\r' || line[n - 1] == ' ')) {
        line[--n] = '\0';
    }
    char *tab1 = strchr(line, '\t');
    if (!tab1 || tab1 == line) return false;
    *tab1 = '\0';
    for (const char *p = line; *p; p++) {
        if (!isdigit((unsigned char)*p)) return false;
    }
    long pid = strtol(line, NULL, 10);
    if (pid <= 0) return false;
    st->pid = (pid_t)pid;

    char *src = tab1 + 1;
    char *tab2 = strchr(src, '\t');
    if (tab2) *tab2 = '\0';
    if (!src[0]) return false;
    snprintf(st->source, sizeof(st->source), "%s", src);

    if (tab2) {
        char *p = tab2 + 1;
        while (*p && st->n_targets < MAX_TARGETS) {
            char *comma = strchr(p, ',');
            if (comma) *comma = '\0';
            if (*p) {
                snprintf(st->targets[st->n_targets++], MAX_NAME_LEN, "%s", p);
            }
            if (!comma) break;
            p = comma + 1;
        }
    }
    return true;
}

static bool pid_is_mirror_daemon(pid_t pid) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%ld/cmdline", (long)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf));
    close(fd);
    if (n <= 0) return false;
    return memmem(buf, (size_t)n, "umbriel-mirror", 14) != NULL
        || memmem(buf, (size_t)n, "overlay_mirror.py", 17) != NULL;
}

static bool pid_is_gone_or_zombie(pid_t pid) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%ld/stat", (long)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return true;
    char buf[512];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) return true;
    buf[n] = '\0';
    char *rp = strrchr(buf, ')');
    if (!rp || rp[1] != ' ' || !rp[2]) return false;
    return rp[2] == 'Z';
}

static void add_unique_name(char list[][MAX_NAME_LEN], int *count, int max_count, const char *name) {
    if (!name || !name[0]) return;
    for (int i = 0; i < *count; i++) {
        if (strcmp(list[i], name) == 0) return;
    }
    if (*count < max_count) {
        snprintf(list[(*count)++], MAX_NAME_LEN, "%s", name);
    }
}

static void stop_existing(const char *state_path, char *const extra[], int n_extra, bool force_unset) {
    MirrorState st;
    bool has_state = read_state(state_path, &st);
    bool clean_exit = false;
    if (has_state && st.pid > 0 && st.pid != getpid() && pid_is_mirror_daemon(st.pid)) {
        if (kill(st.pid, SIGTERM) == 0) {
            for (int i = 0; i < 50; i++) {
                if (pid_is_gone_or_zombie(st.pid)) {
                    clean_exit = true;
                    break;
                }
                sleep_ms(10);
            }
        }
    }
    if (force_unset || !clean_exit) {
        char to_unset[MAX_ISOLATED][MAX_NAME_LEN];
        int n_unset = 0;
        if (has_state) {
            add_unique_name(to_unset, &n_unset, MAX_ISOLATED, st.source);
            for (int i = 0; i < st.n_targets; i++) {
                add_unique_name(to_unset, &n_unset, MAX_ISOLATED, st.targets[i]);
            }
        }
        for (int i = 0; i < n_extra; i++) {
            add_unique_name(to_unset, &n_unset, MAX_ISOLATED, extra[i]);
        }
        for (int i = 0; i < n_unset; i++) {
            umbriel_unset_pos(to_unset[i]);
        }
    }
    unlink(state_path);
}

/* ---------- Minimal Recursive-Descent JSON Helpers (for umbriel subscribe) ---------- */

static const char *json_ws(const char *p) {
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
    return p;
}

static const char *json_parse_str(const char *p, char *out, size_t cap) {
    p = json_ws(p);
    if (*p != '"') return NULL;
    p++;
    size_t used = 0;
    while (*p && *p != '"') {
        char c = *p++;
        if (c == '\\') {
            if (!*p) return NULL;
            char e = *p++;
            switch (e) {
                case '"': c = '"'; break;
                case '\\': c = '\\'; break;
                case '/': c = '/'; break;
                case 'b': c = '\b'; break;
                case 'f': c = '\f'; break;
                case 'n': c = '\n'; break;
                case 'r': c = '\r'; break;
                case 't': c = '\t'; break;
                case 'u': {
                    unsigned int code = 0;
                    for (int k = 0; k < 4; k++) {
                        if (!isxdigit((unsigned char)p[k])) return NULL;
                        code <<= 4;
                        if (p[k] >= '0' && p[k] <= '9') code |= (unsigned int)(p[k] - '0');
                        else if (p[k] >= 'a' && p[k] <= 'f') code |= (unsigned int)(p[k] - 'a' + 10);
                        else code |= (unsigned int)(p[k] - 'A' + 10);
                    }
                    p += 4;
                    c = (code < 0x80) ? (char)code : '?';
                    break;
                }
                default: c = e; break;
            }
        }
        if (out && used + 1 < cap) out[used++] = c;
    }
    if (*p != '"') return NULL;
    if (out && cap > 0) out[used] = '\0';
    return p + 1;
}

static const char *json_skip_value(const char *p, int depth) {
    if (depth > 64) return NULL;
    p = json_ws(p);
    if (*p == '"') return json_parse_str(p, NULL, 0);
    if (*p == '{') {
        p = json_ws(p + 1);
        if (*p == '}') return p + 1;
        for (;;) {
            p = json_parse_str(p, NULL, 0);
            if (!p) return NULL;
            p = json_ws(p);
            if (*p != ':') return NULL;
            p = json_skip_value(p + 1, depth + 1);
            if (!p) return NULL;
            p = json_ws(p);
            if (*p == '}') return p + 1;
            if (*p != ',') return NULL;
            p++;
        }
    }
    if (*p == '[') {
        p = json_ws(p + 1);
        if (*p == ']') return p + 1;
        for (;;) {
            p = json_skip_value(p, depth + 1);
            if (!p) return NULL;
            p = json_ws(p);
            if (*p == ']') return p + 1;
            if (*p != ',') return NULL;
            p++;
        }
    }
    if (strncmp(p, "true", 4) == 0) return p + 4;
    if (strncmp(p, "false", 5) == 0) return p + 5;
    if (strncmp(p, "null", 4) == 0) return p + 4;
    if (*p == '-' || isdigit((unsigned char)*p)) {
        char *end = NULL;
        (void)strtod(p, &end);
        return (end && end != p) ? end : NULL;
    }
    return NULL;
}

static const char *json_parse_bool(const char *p, bool *out) {
    p = json_ws(p);
    if (strncmp(p, "true", 4) == 0) { *out = true; return p + 4; }
    if (strncmp(p, "false", 5) == 0) { *out = false; return p + 5; }
    return json_skip_value(p, 0);
}

static const char *json_parse_str_or_null(const char *p, char *out, size_t cap) {
    p = json_ws(p);
    if (*p == '"') return json_parse_str(p, out, cap);
    if (out && cap > 0) out[0] = '\0';
    return json_skip_value(p, 0);
}

static const char *json_parse_i64(const char *p, int64_t *out) {
    p = json_ws(p);
    if (*p == '-' || isdigit((unsigned char)*p)) {
        char *end = NULL;
        long long v = strtoll(p, &end, 10);
        if (end && end != p) {
            *out = (int64_t)v;
            if (*end == '.' || *end == 'e' || *end == 'E') {
                return json_skip_value(p, 0);
            }
            return end;
        }
    }
    return json_skip_value(p, 0);
}

/* ---------- OverlayMirror Application State ---------- */

typedef struct {
    bool active;
    uint32_t oid;
    uint32_t gname;
    char name[MAX_NAME_LEN];
} WlOutputInfo;

typedef struct {
    bool active;
    char name[MAX_NAME_LEN];
    uint32_t surf;
    uint32_t vp;
    uint32_t ls;
    int w, h;
    bool configured;
    uint32_t sub;
    uint32_t sub_surf;
    uint32_t sub_vp;
    int opq_w, opq_h;
    int sub_opq_w, sub_opq_h;
    char foreign_sig[1024];
} TargetSurf;

typedef struct {
    uint32_t wl_buf;
    uint32_t pool;
    void *bo;
    int fd;
} CaptureBuf;

typedef struct {
    uint32_t fmt;
    uint64_t mods[MAX_MODS_PER_FMT];
    size_t nmods;
} DmabufFmt;

typedef struct {
    char source[MAX_NAME_LEN];
    char state_path[PATH_MAX];
    bool running;

    WlConn wl;
    uint32_t reg_oid;
    uint32_t g_compositor;
    uint32_t g_shm;
    uint32_t g_subcompositor;
    uint32_t g_viewporter;
    uint32_t g_layer_shell;
    uint32_t g_dmabuf;
    uint32_t g_cap_src_mgr;
    uint32_t g_cap_mgr;

    WlOutputInfo outputs[MAX_OUTPUTS];
    TargetSurf targets[MAX_TARGETS];
    int n_targets;

    CaptureBuf buffers[N_BUFS];
    int n_bufs;
    int buf_idx;
    int last_presented_idx;
    bool has_last_frame;
    uint32_t last_frame_xf;

    GbmHelper gbm;
    bool gbm_open;

    uint32_t capture_src;
    uint32_t session;
    uint32_t frame;
    uint32_t frame_xf;
    uint32_t bw, bh;
    bool need_realloc;

    uint32_t shm_fmts[MAX_SHM_FMTS];
    size_t n_shm_fmts;
    DmabufFmt dmabuf_fmts[MAX_DMABUF_FMTS];
    size_t n_dmabuf_fmts;
    uint64_t dmabuf_dev;
    bool has_dmabuf_dev;

    uint32_t black_buf;
    uint32_t black_pool;
    int black_fd;

    pid_t sub_pid;
    int sub_fd;

    char isolated[MAX_ISOLATED][MAX_NAME_LEN];
    int n_isolated;
} OverlayMirror;

/* Forward declarations */
static void create_target_surface(OverlayMirror *app, TargetSurf *st);
static void destroy_target_surface(OverlayMirror *app, TargetSurf *st);
static void start_session(OverlayMirror *app);
static void maybe_capture(OverlayMirror *app);
static void present_buffer(OverlayMirror *app, uint32_t wbuf, uint32_t xf);

static uint32_t find_output_oid(const OverlayMirror *app, const char *name) {
    for (int i = 0; i < MAX_OUTPUTS; i++) {
        if (app->outputs[i].active && strcmp(app->outputs[i].name, name) == 0) {
            return app->outputs[i].oid;
        }
    }
    return 0;
}

static int active_output_count(const OverlayMirror *app) {
    int c = 0;
    for (int i = 0; i < MAX_OUTPUTS; i++) {
        if (app->outputs[i].active) c++;
    }
    return c;
}

static TargetSurf *find_target(OverlayMirror *app, const char *name) {
    for (int i = 0; i < app->n_targets; i++) {
        if (app->targets[i].active && strcmp(app->targets[i].name, name) == 0) {
            return &app->targets[i];
        }
    }
    return NULL;
}

static int active_target_count(const OverlayMirror *app) {
    int c = 0;
    for (int i = 0; i < app->n_targets; i++) {
        if (app->targets[i].active) c++;
    }
    return c;
}

/* ---------- Wayland Event Callbacks ---------- */

static void on_output(void *ctx, void *obj, uint32_t oid, uint32_t op,
                      const uint8_t *data, uint32_t len) {
    (void)ctx;
    (void)oid;
    WlOutputInfo *info = (WlOutputInfo *)obj;
    if (op == 4 && len >= 4) {
        uint32_t slen = rd_u32(data);
        if (slen > 0 && slen <= len - 4) {
            size_t cp = slen - 1;
            if (cp >= sizeof(info->name)) cp = sizeof(info->name) - 1;
            memcpy(info->name, data + 4, cp);
            info->name[cp] = '\0';
        }
    }
}

static void on_registry(void *ctx, void *obj, uint32_t oid, uint32_t op,
                        const uint8_t *data, uint32_t len) {
    (void)obj;
    (void)oid;
    OverlayMirror *app = (OverlayMirror *)ctx;
    if (op == 0 && len >= 12) {
        uint32_t name = rd_u32(data);
        uint32_t slen = rd_u32(data + 4);
        size_t padded = (slen + 3U) & ~3U;
        if (slen == 0 || 8 + padded + 4 > len) return;
        char iface[128];
        size_t cp = slen - 1;
        if (cp >= sizeof(iface)) cp = sizeof(iface) - 1;
        memcpy(iface, data + 8, cp);
        iface[cp] = '\0';
        uint32_t ver = rd_u32(data + 8 + padded);

        struct {
            const char *name;
            uint32_t max_ver;
            uint32_t *slot;
        } want[] = {
            { "wl_compositor", 6, &app->g_compositor },
            { "wl_shm", 1, &app->g_shm },
            { "wl_subcompositor", 1, &app->g_subcompositor },
            { "wp_viewporter", 1, &app->g_viewporter },
            { "zwlr_layer_shell_v1", 4, &app->g_layer_shell },
            { "zwp_linux_dmabuf_v1", 4, &app->g_dmabuf },
            { "ext_output_image_capture_source_manager_v1", 1, &app->g_cap_src_mgr },
            { "ext_image_copy_capture_manager_v1", 1, &app->g_cap_mgr },
        };

        for (size_t i = 0; i < sizeof(want) / sizeof(want[0]); i++) {
            if (strcmp(iface, want[i].name) == 0 && *want[i].slot == 0) {
                uint32_t bind_ver = ver < want[i].max_ver ? ver : want[i].max_ver;
                uint32_t new_oid = wl_new_id(&app->wl, NULL, NULL);
                uint8_t msg[256];
                wr_u32(msg, name);
                size_t sp = wl_pack_str(msg + 4, sizeof(msg) - 12, iface);
                if (sp == 0) return;
                wr_u32(msg + 4 + sp, bind_ver);
                wr_u32(msg + 8 + sp, new_oid);
                wl_send(&app->wl, app->reg_oid, 0, msg, 12 + sp, NULL, 0);
                *want[i].slot = new_oid;
                return;
            }
        }

        if (strcmp(iface, "wl_output") == 0) {
            for (int i = 0; i < MAX_OUTPUTS; i++) {
                if (!app->outputs[i].active) {
                    WlOutputInfo *inf = &app->outputs[i];
                    memset(inf, 0, sizeof(*inf));
                    inf->active = true;
                    inf->gname = name;
                    uint32_t bind_ver = ver < 4 ? ver : 4;
                    uint32_t new_oid = wl_new_id(&app->wl, on_output, inf);
                    inf->oid = new_oid;
                    uint8_t msg[256];
                    wr_u32(msg, name);
                    size_t sp = wl_pack_str(msg + 4, sizeof(msg) - 12, iface);
                    if (sp == 0) return;
                    wr_u32(msg + 4 + sp, bind_ver);
                    wr_u32(msg + 8 + sp, new_oid);
                    wl_send(&app->wl, app->reg_oid, 0, msg, 12 + sp, NULL, 0);
                    return;
                }
            }
        }
    } else if (op == 1 && len >= 4) {
        uint32_t gname = rd_u32(data);
        for (int i = 0; i < MAX_OUTPUTS; i++) {
            if (app->outputs[i].active && app->outputs[i].gname == gname) {
                char oname[MAX_NAME_LEN];
                snprintf(oname, sizeof(oname), "%s", app->outputs[i].name);
                wl_clear_handler(&app->wl, app->outputs[i].oid);
                app->outputs[i].active = false;
                if (strcmp(oname, app->source) == 0) {
                    app->running = false;
                } else {
                    TargetSurf *st = find_target(app, oname);
                    if (st) {
                        destroy_target_surface(app, st);
                        st->active = false;
                        if (active_target_count(app) == 0) app->running = false;
                    }
                }
                return;
            }
        }
    }
}

static uint32_t create_empty_region(OverlayMirror *app) {
    uint32_t rid = wl_new_id(&app->wl, NULL, NULL);
    wl_send_u32(&app->wl, app->g_compositor, 1, rid);
    return rid;
}

static uint32_t create_opaque_region(OverlayMirror *app, int w, int h) {
    uint32_t rid = wl_new_id(&app->wl, NULL, NULL);
    wl_send_u32(&app->wl, app->g_compositor, 1, rid);
    wl_send_4i32(&app->wl, rid, 1, 0, 0, w, h);
    return rid;
}

static uint32_t ensure_black_buf(OverlayMirror *app) {
    if (app->black_buf) return app->black_buf;
    if (!app->g_shm) return 0;
    app->black_fd = memfd_create("bmc-black", MFD_CLOEXEC);
    if (app->black_fd < 0) return 0;
    if (ftruncate(app->black_fd, 4) < 0) {
        close(app->black_fd);
        app->black_fd = -1;
        return 0;
    }
    const uint8_t px[4] = { 0x00, 0x00, 0x00, 0xff };
    if (pwrite(app->black_fd, px, 4, 0) != 4) {
        close(app->black_fd);
        app->black_fd = -1;
        return 0;
    }
    app->black_pool = wl_new_id(&app->wl, NULL, NULL);
    uint8_t p[8];
    wr_u32(p, app->black_pool);
    wr_i32(p + 4, 4);
    wl_send(&app->wl, app->g_shm, 0, p, sizeof(p), &app->black_fd, 1);

    app->black_buf = wl_new_id(&app->wl, NULL, NULL);
    uint8_t b[24];
    wr_u32(b, app->black_buf);
    wr_i32(b + 4, 0);
    wr_i32(b + 8, 1);
    wr_i32(b + 12, 1);
    wr_i32(b + 16, 4);
    wr_u32(b + 20, 1); /* WL_SHM_FORMAT_XRGB8888 */
    wl_send(&app->wl, app->black_pool, 0, b, sizeof(b), NULL, 0);
    return app->black_buf;
}

static void destroy_subsurface(OverlayMirror *app, TargetSurf *st) {
    if (st->sub_vp) { wl_send_empty(&app->wl, st->sub_vp, 0); st->sub_vp = 0; }
    if (st->sub) { wl_send_empty(&app->wl, st->sub, 0); st->sub = 0; }
    if (st->sub_surf) { wl_send_empty(&app->wl, st->sub_surf, 0); st->sub_surf = 0; }
    st->sub_opq_w = 0;
    st->sub_opq_h = 0;
}

static void destroy_target_surface(OverlayMirror *app, TargetSurf *st) {
    destroy_subsurface(app, st);
    if (st->ls) {
        wl_clear_handler(&app->wl, st->ls);
        wl_send_empty(&app->wl, st->ls, 7);
        st->ls = 0;
    }
    if (st->vp) { wl_send_empty(&app->wl, st->vp, 0); st->vp = 0; }
    if (st->surf) { wl_send_empty(&app->wl, st->surf, 0); st->surf = 0; }
    st->w = 0;
    st->h = 0;
    st->configured = false;
    st->opq_w = 0;
    st->opq_h = 0;
}

static void on_layer_surface(void *ctx, void *obj, uint32_t oid, uint32_t op,
                             const uint8_t *data, uint32_t len) {
    (void)oid;
    OverlayMirror *app = (OverlayMirror *)ctx;
    TargetSurf *st = (TargetSurf *)obj;
    if (op == 0 && len >= 12) {
        uint32_t serial = rd_u32(data);
        uint32_t w = rd_u32(data + 4);
        uint32_t h = rd_u32(data + 8);
        wl_send_u32(&app->wl, st->ls, 6, serial);
        st->w = (int)w;
        st->h = (int)h;
        st->configured = true;
        /* Immediately re-present last completed frame if available (handles static source on remap) */
        if (app->has_last_frame && app->last_presented_idx >= 0 &&
            app->last_presented_idx < app->n_bufs &&
            app->last_presented_idx != app->buf_idx &&
            app->buffers[app->last_presented_idx].wl_buf != 0) {
            present_buffer(app, app->buffers[app->last_presented_idx].wl_buf, app->last_frame_xf);
        }
    } else if (op == 1) {
        if (st->active && find_output_oid(app, st->name)) {
            create_target_surface(app, st);
        }
    }
}

static void create_target_surface(OverlayMirror *app, TargetSurf *st) {
    destroy_target_surface(app, st);
    uint32_t out_oid = find_output_oid(app, st->name);
    if (!out_oid) return;

    uint32_t surf = wl_new_id(&app->wl, NULL, NULL);
    wl_send_u32(&app->wl, app->g_compositor, 0, surf);
    uint32_t empty = create_empty_region(app);
    wl_send_u32(&app->wl, surf, 5, empty);  /* set_input_region */
    wl_send_empty(&app->wl, empty, 0);      /* destroy region */

    uint32_t vp = wl_new_id(&app->wl, NULL, NULL);
    wl_send_2u32(&app->wl, app->g_viewporter, 1, vp, surf);

    uint32_t ls = wl_new_id(&app->wl, on_layer_surface, st);
    st->surf = surf;
    st->vp = vp;
    st->ls = ls;

    uint8_t msg[128];
    wr_u32(msg, ls);
    wr_u32(msg + 4, surf);
    wr_u32(msg + 8, out_oid);
    wr_u32(msg + 12, 3); /* ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY */
    size_t sp = wl_pack_str(msg + 16, sizeof(msg) - 16, "bmc-mirror");
    wl_send(&app->wl, app->g_layer_shell, 0, msg, 16 + sp, NULL, 0);

    wl_send_2u32(&app->wl, ls, 0, 0, 0);             /* set_size(0, 0) */
    wl_send_u32(&app->wl, ls, 1, 15);                /* set_anchor(T|B|L|R) */
    uint8_t ez[4];
    wr_i32(ez, -1);
    wl_send(&app->wl, ls, 2, ez, sizeof(ez), NULL, 0); /* set_exclusive_zone(-1) */
    wl_send_u32(&app->wl, ls, 4, 0);                 /* set_keyboard_interactivity(0) */
    wl_send_empty(&app->wl, surf, 6);                /* commit */
}

/* ---------- Buffer Allocation (Zero-Copy DMA-BUF + wl_shm Fallback) ---------- */

static void free_buffers(OverlayMirror *app) {
    for (int i = 0; i < app->n_bufs; i++) {
        CaptureBuf *b = &app->buffers[i];
        if (b->wl_buf && !app->wl.dead) wl_send_empty(&app->wl, b->wl_buf, 0);
        if (b->pool && !app->wl.dead) wl_send_empty(&app->wl, b->pool, 1);
        if (b->bo && app->gbm_open) app->gbm.bo_destroy(b->bo);
        if (b->fd >= 0) close(b->fd);
        memset(b, 0, sizeof(*b));
        b->fd = -1;
    }
    app->n_bufs = 0;
    app->buf_idx = 0;
    app->last_presented_idx = -1;
    app->has_last_frame = false;
}

static bool alloc_buffers(OverlayMirror *app) {
    free_buffers(app);
    if (app->bw == 0 || app->bh == 0 || app->bw > 16384 || app->bh > 16384) return false;

    /* 1. Prefer zero-copy DMA-BUF via libgbm.so.1 (enables hardware Direct Scanout) */
    if (app->g_dmabuf && app->has_dmabuf_dev && app->n_dmabuf_fmts > 0) {
        bool gbm_ready = app->gbm_open && app->gbm.dev_t_val == app->dmabuf_dev;
        if (!gbm_ready) {
            if (app->gbm_open) {
                gbm_close(&app->gbm);
                app->gbm_open = false;
            }
            if (gbm_init(&app->gbm, app->dmabuf_dev)) {
                app->gbm_open = true;
                gbm_ready = true;
            }
        }
        if (gbm_ready) {
            const DmabufFmt *chosen = &app->dmabuf_fmts[0];
            for (size_t i = 0; i < app->n_dmabuf_fmts; i++) {
                if (app->dmabuf_fmts[i].fmt == DRM_XR24) { chosen = &app->dmabuf_fmts[i]; break; }
            }
            if (chosen->fmt != DRM_XR24) {
                for (size_t i = 0; i < app->n_dmabuf_fmts; i++) {
                    if (app->dmabuf_fmts[i].fmt == DRM_AR24) { chosen = &app->dmabuf_fmts[i]; break; }
                }
            }

            bool all_ok = true;
            for (int i = 0; i < N_BUFS; i++) {
                void *bo = NULL;
                uint64_t mod = 0;
                GbmPlane planes[MAX_PLANES];
                int nplanes = 0;
                if (!gbm_alloc(&app->gbm, app->bw, app->bh, chosen->fmt,
                               chosen->mods, chosen->nmods, &bo, &mod, planes, &nplanes)) {
                    all_ok = false;
                    break;
                }
                uint32_t params = wl_new_id(&app->wl, NULL, NULL);
                wl_send_u32(&app->wl, app->g_dmabuf, 1, params);
                for (int p = 0; p < nplanes; p++) {
                    uint8_t addp[20];
                    wr_u32(addp, (uint32_t)p);
                    wr_u32(addp + 4, planes[p].offset);
                    wr_u32(addp + 8, planes[p].stride);
                    wr_u32(addp + 12, (uint32_t)(mod >> 32));
                    wr_u32(addp + 16, (uint32_t)(mod & 0xFFFFFFFFU));
                    wl_send(&app->wl, params, 1, addp, sizeof(addp), &planes[p].fd, 1);
                    close(planes[p].fd);
                }
                uint32_t wbuf = wl_new_id(&app->wl, NULL, NULL);
                uint8_t imp[20];
                wr_u32(imp, wbuf);
                wr_i32(imp + 4, (int32_t)app->bw);
                wr_i32(imp + 8, (int32_t)app->bh);
                wr_u32(imp + 12, chosen->fmt);
                wr_u32(imp + 16, 0);
                wl_send(&app->wl, params, 3, imp, sizeof(imp), NULL, 0);
                wl_send_empty(&app->wl, params, 0);

                app->buffers[i].wl_buf = wbuf;
                app->buffers[i].pool = 0;
                app->buffers[i].bo = bo;
                app->buffers[i].fd = -1;
                app->n_bufs = i + 1;
            }
            if (all_ok) {
                app->buf_idx = 0;
                return true;
            }
            free_buffers(app);
        }
    }

    /* 2. Automatic wl_shm fallback via memfd_create */
    if (!app->g_shm) return false;
    uint32_t fmt = 1; /* WL_SHM_FORMAT_XRGB8888 */
    if (app->n_shm_fmts > 0) {
        bool has_xrgb = false;
        for (size_t i = 0; i < app->n_shm_fmts; i++) {
            if (app->shm_fmts[i] == 1) { has_xrgb = true; break; }
        }
        if (!has_xrgb) fmt = app->shm_fmts[0];
    }
    uint64_t stride64 = (uint64_t)app->bw * 4ULL;
    uint64_t size64 = stride64 * (uint64_t)app->bh;
    if (size64 == 0 || size64 > (uint64_t)INT32_MAX) return false;
    int32_t stride = (int32_t)stride64;
    int32_t size = (int32_t)size64;

    for (int i = 0; i < N_BUFS; i++) {
        int fd = memfd_create("bmc-shm", MFD_CLOEXEC);
        if (fd < 0 || ftruncate(fd, (off_t)size) < 0) {
            if (fd >= 0) close(fd);
            free_buffers(app);
            return false;
        }
        uint32_t pool = wl_new_id(&app->wl, NULL, NULL);
        uint8_t pp[8];
        wr_u32(pp, pool);
        wr_i32(pp + 4, size);
        wl_send(&app->wl, app->g_shm, 0, pp, sizeof(pp), &fd, 1);

        uint32_t wbuf = wl_new_id(&app->wl, NULL, NULL);
        uint8_t bp[24];
        wr_u32(bp, wbuf);
        wr_i32(bp + 4, 0);
        wr_i32(bp + 8, (int32_t)app->bw);
        wr_i32(bp + 12, (int32_t)app->bh);
        wr_i32(bp + 16, stride);
        wr_u32(bp + 20, fmt);
        wl_send(&app->wl, pool, 0, bp, sizeof(bp), NULL, 0);

        app->buffers[i].wl_buf = wbuf;
        app->buffers[i].pool = pool;
        app->buffers[i].bo = NULL;
        app->buffers[i].fd = fd;
        app->n_bufs = i + 1;
    }
    app->buf_idx = 0;
    return true;
}

/* ---------- Capture Session, Frame Presentation & Compositing ---------- */

static void present_buffer(OverlayMirror *app, uint32_t wbuf, uint32_t xf) {
    for (int i = 0; i < app->n_targets; i++) {
        TargetSurf *st = &app->targets[i];
        if (!st->active || !st->configured || st->w <= 0 || st->h <= 0 || !st->surf) continue;
        int tw = st->w, th = st->h;
        FitRect fr = fit_rect((int)app->bw, (int)app->bh, xf, tw, th);
        if (fr.direct) {
            destroy_subsurface(app, st);
            wl_send_3u32(&app->wl, st->surf, 1, wbuf, 0, 0); /* attach */
            wl_send_u32(&app->wl, st->surf, 7, xf);          /* set_buffer_transform */
            wl_send_2u32(&app->wl, st->vp, 2, (uint32_t)tw, (uint32_t)th);
            if (st->opq_w != tw || st->opq_h != th) {
                uint32_t opq = create_opaque_region(app, tw, th);
                wl_send_u32(&app->wl, st->surf, 4, opq);
                wl_send_empty(&app->wl, opq, 0);
                st->opq_w = tw;
                st->opq_h = th;
            }
            wl_send_4i32(&app->wl, st->surf, 9, 0, 0, (int32_t)app->bw, (int32_t)app->bh);
            wl_send_empty(&app->wl, st->surf, 6);
        } else {
            /* Letterbox: opaque 1x1 black parent + centered sync subsurface */
            if (!st->sub) {
                uint32_t ssurf = wl_new_id(&app->wl, NULL, NULL);
                wl_send_u32(&app->wl, app->g_compositor, 0, ssurf);
                uint32_t empty = create_empty_region(app);
                wl_send_u32(&app->wl, ssurf, 5, empty);
                wl_send_empty(&app->wl, empty, 0);

                uint32_t sub = wl_new_id(&app->wl, NULL, NULL);
                wl_send_3u32(&app->wl, app->g_subcompositor, 1, sub, ssurf, st->surf);
                wl_send_empty(&app->wl, sub, 4); /* set_sync */

                uint32_t svp = wl_new_id(&app->wl, NULL, NULL);
                wl_send_2u32(&app->wl, app->g_viewporter, 1, svp, ssurf);

                st->sub = sub;
                st->sub_surf = ssurf;
                st->sub_vp = svp;
                st->sub_opq_w = 0;
                st->sub_opq_h = 0;
            }
            uint32_t bbuf = ensure_black_buf(app);
            wl_send_3u32(&app->wl, st->surf, 1, bbuf, 0, 0);
            wl_send_2u32(&app->wl, st->vp, 2, (uint32_t)tw, (uint32_t)th);
            if (st->opq_w != tw || st->opq_h != th) {
                uint32_t opq = create_opaque_region(app, tw, th);
                wl_send_u32(&app->wl, st->surf, 4, opq);
                wl_send_empty(&app->wl, opq, 0);
                st->opq_w = tw;
                st->opq_h = th;
            }
            wl_send_4i32(&app->wl, st->surf, 9, 0, 0, 1, 1);

            uint8_t pos_p[8];
            wr_i32(pos_p, fr.ox);
            wr_i32(pos_p + 4, fr.oy);
            wl_send(&app->wl, st->sub, 1, pos_p, sizeof(pos_p), NULL, 0);
            wl_send_3u32(&app->wl, st->sub_surf, 1, wbuf, 0, 0);
            wl_send_u32(&app->wl, st->sub_surf, 7, xf);
            wl_send_2u32(&app->wl, st->sub_vp, 2, (uint32_t)fr.fw, (uint32_t)fr.fh);
            if (st->sub_opq_w != fr.fw || st->sub_opq_h != fr.fh) {
                uint32_t sopq = create_opaque_region(app, fr.fw, fr.fh);
                wl_send_u32(&app->wl, st->sub_surf, 4, sopq);
                wl_send_empty(&app->wl, sopq, 0);
                st->sub_opq_w = fr.fw;
                st->sub_opq_h = fr.fh;
            }
            wl_send_4i32(&app->wl, st->sub_surf, 9, 0, 0, (int32_t)app->bw, (int32_t)app->bh);
            wl_send_empty(&app->wl, st->sub_surf, 6);
            wl_send_empty(&app->wl, st->surf, 6);
        }
    }
}

static void on_frame(void *ctx, void *obj, uint32_t oid, uint32_t op,
                     const uint8_t *data, uint32_t len) {
    (void)obj;
    OverlayMirror *app = (OverlayMirror *)ctx;
    if (oid != app->frame) return;

    if (op == 0 && len >= 4) {
        app->frame_xf = rd_u32(data);
    } else if (op == 3) {
        wl_clear_handler(&app->wl, app->frame);
        wl_send_empty(&app->wl, app->frame, 0);
        app->frame = 0;

        int presented = app->buf_idx;
        if (presented >= 0 && presented < app->n_bufs) {
            present_buffer(app, app->buffers[presented].wl_buf, app->frame_xf);
            app->last_presented_idx = presented;
            app->last_frame_xf = app->frame_xf;
            app->has_last_frame = true;
            app->buf_idx = (app->buf_idx + 1) % app->n_bufs;
        }
        maybe_capture(app);
    } else if (op == 4 && len >= 4) {
        uint32_t reason = rd_u32(data);
        wl_clear_handler(&app->wl, app->frame);
        wl_send_empty(&app->wl, app->frame, 0);
        app->frame = 0;
        if (reason == 1) {
            app->need_realloc = true;
            maybe_capture(app);
        } else if (reason == 2) {
            if (find_output_oid(app, app->source)) {
                start_session(app);
            } else {
                app->running = false;
            }
        } else {
            maybe_capture(app);
        }
    }
}

static void maybe_capture(OverlayMirror *app) {
    if (!app->session || app->frame || !app->running || app->wl.dead) return;
    if (app->need_realloc || app->n_bufs == 0) {
        app->need_realloc = false;
        if (!alloc_buffers(app)) return;
    }
    app->frame_xf = 0;
    app->frame = wl_new_id(&app->wl, on_frame, NULL);
    wl_send_u32(&app->wl, app->session, 0, app->frame);
    wl_send_u32(&app->wl, app->frame, 1, app->buffers[app->buf_idx].wl_buf);
    wl_send_4i32(&app->wl, app->frame, 2, 0, 0, (int32_t)app->bw, (int32_t)app->bh);
    wl_send_empty(&app->wl, app->frame, 3);
}

static void on_session(void *ctx, void *obj, uint32_t oid, uint32_t op,
                       const uint8_t *data, uint32_t len) {
    (void)obj;
    OverlayMirror *app = (OverlayMirror *)ctx;
    if (oid != app->session) return;

    if (op == 0 && len >= 8) {
        app->bw = rd_u32(data);
        app->bh = rd_u32(data + 4);
    } else if (op == 1 && len >= 4) {
        if (app->n_shm_fmts < MAX_SHM_FMTS) {
            app->shm_fmts[app->n_shm_fmts++] = rd_u32(data);
        }
    } else if (op == 2 && len >= 4) {
        uint32_t alen = rd_u32(data);
        if (alen > 0 && alen <= len - 4) {
            uint64_t dev = 0;
            size_t cp = alen < sizeof(dev) ? alen : sizeof(dev);
            memcpy(&dev, data + 4, cp);
            app->dmabuf_dev = dev;
            app->has_dmabuf_dev = true;
        }
    } else if (op == 3 && len >= 8) {
        uint32_t fmt = rd_u32(data);
        uint32_t alen = rd_u32(data + 4);
        if (alen <= len - 8) {
            size_t cnt = alen / 8;
            DmabufFmt *slot = NULL;
            for (size_t i = 0; i < app->n_dmabuf_fmts; i++) {
                if (app->dmabuf_fmts[i].fmt == fmt) { slot = &app->dmabuf_fmts[i]; break; }
            }
            if (!slot && app->n_dmabuf_fmts < MAX_DMABUF_FMTS) {
                slot = &app->dmabuf_fmts[app->n_dmabuf_fmts++];
                slot->fmt = fmt;
                slot->nmods = 0;
            }
            if (slot) {
                slot->nmods = 0;
                for (size_t i = 0; i < cnt && slot->nmods < MAX_MODS_PER_FMT; i++) {
                    slot->mods[slot->nmods++] = rd_u64(data + 8 + i * 8);
                }
            }
        }
    } else if (op == 4) {
        app->need_realloc = true;
        if (!app->frame) maybe_capture(app);
    } else if (op == 5) {
        if (find_output_oid(app, app->source)) {
            start_session(app);
        } else {
            app->running = false;
        }
    }
}

static void start_session(OverlayMirror *app) {
    if (app->frame) {
        wl_clear_handler(&app->wl, app->frame);
        wl_send_empty(&app->wl, app->frame, 0);
        app->frame = 0;
    }
    if (app->session) {
        wl_clear_handler(&app->wl, app->session);
        wl_send_empty(&app->wl, app->session, 1);
        app->session = 0;
    }
    if (app->capture_src) {
        wl_send_empty(&app->wl, app->capture_src, 0);
        app->capture_src = 0;
    }
    uint32_t src_oid = find_output_oid(app, app->source);
    if (!src_oid) {
        app->running = false;
        return;
    }
    app->n_shm_fmts = 0;
    app->n_dmabuf_fmts = 0;
    app->has_dmabuf_dev = false;

    app->capture_src = wl_new_id(&app->wl, NULL, NULL);
    wl_send_2u32(&app->wl, app->g_cap_src_mgr, 0, app->capture_src, src_oid);

    app->session = wl_new_id(&app->wl, on_session, NULL);
    wl_send_3u32(&app->wl, app->g_cap_mgr, 0, app->session, app->capture_src, 1); /* paint_cursors=1 */
}

/* ---------- Isolation & Focus Guard ---------- */

static bool is_source_focused(const OverlayMirror *app) {
    char out[65536];
    char *argv[] = { "umbriel", "outputs", NULL };
    if (run_umbriel(argv, out, sizeof(out)) != 0) return true;

    bool in_src = false;
    char *p = out;
    while (*p) {
        char *nl = strchr(p, '\n');
        if (nl) *nl = '\0';
        if (*p && *p != ' ' && *p != '\t') {
            char name[MAX_NAME_LEN];
            size_t i = 0;
            while (p[i] && p[i] != ' ' && p[i] != '\t' && i + 1 < sizeof(name)) {
                name[i] = p[i];
                i++;
            }
            name[i] = '\0';
            in_src = (strcmp(name, app->source) == 0);
        } else if (in_src && strstr(p, "Focused:") != NULL) {
            return strstr(p, "yes") != NULL;
        }
        if (!nl) break;
        p = nl + 1;
    }
    return false;
}

static void warp_focus_to_source(const OverlayMirror *app, bool warp_cursor) {
    if (warp_cursor) {
        char *argv_on[] = { "umbriel", "config", "set", "input.cursor.follows_focus", "true", NULL };
        run_umbriel(argv_on, NULL, 0);
    }
    int n_out = active_output_count(app) + 1;
    if (n_out < 2) n_out = 2;
    for (int i = 0; i < n_out && !g_stop; i++) {
        if (is_source_focused(app)) break;
        char *argv_next[] = { "umbriel", "msg", "output-focus-next", NULL };
        run_umbriel(argv_next, NULL, 0);
        sleep_ms(20);
    }
    if (warp_cursor) {
        char *argv_off[] = { "umbriel", "config", "unset", "input.cursor.follows_focus", NULL };
        run_umbriel(argv_off, NULL, 0);
    }
}

static void isolate_and_focus(OverlayMirror *app) {
    int sx = 0, sy = 0, base = 0;
    char out[65536];
    char *argv[] = { "umbriel", "outputs", NULL };
    if (run_umbriel(argv, out, sizeof(out)) == 0) {
        bool in_src = false;
        char *p = out;
        while (*p) {
            char *nl = strchr(p, '\n');
            if (nl) *nl = '\0';
            if (*p && *p != ' ' && *p != '\t') {
                char name[MAX_NAME_LEN];
                size_t i = 0;
                while (p[i] && p[i] != ' ' && p[i] != '\t' && i + 1 < sizeof(name)) {
                    name[i] = p[i];
                    i++;
                }
                name[i] = '\0';
                in_src = (strcmp(name, app->source) == 0);
            } else if (in_src) {
                char *pos = strstr(p, "Position:");
                if (pos) {
                    int x = 0, y = 0;
                    if (sscanf(pos + 9, " %d , %d", &x, &y) == 2 ||
                        sscanf(pos + 9, " %d %d", &x, &y) == 2) {
                        sx = x;
                        sy = y;
                        if (sx >= 8000 || sy >= 8000) {
                            base = (sx > sy ? sx : sy) + 10000;
                        }
                    }
                }
            }
            if (!nl) break;
            p = nl + 1;
        }
    }

    umbriel_set_pos(app->source, sx, sy);
    add_unique_name(app->isolated, &app->n_isolated, MAX_ISOLATED, app->source);

    int idx = 1;
    for (int i = 0; i < app->n_targets; i++) {
        if (!app->targets[i].active) continue;
        int off = base + 10000 * idx++;
        umbriel_set_pos(app->targets[i].name, off, off);
        add_unique_name(app->isolated, &app->n_isolated, MAX_ISOLATED, app->targets[i].name);
    }
    warp_focus_to_source(app, true);
}

/* ---------- Umbriel Subscribe Event Processing ---------- */

typedef struct {
    char ns[128];
    int64_t id;
    int64_t pid;
} ForeignLayer;

static int cmp_foreign_layer(const void *a, const void *b) {
    const ForeignLayer *la = (const ForeignLayer *)a;
    const ForeignLayer *lb = (const ForeignLayer *)b;
    int c = strcmp(la->ns, lb->ns);
    if (c != 0) return c;
    if (la->id != lb->id) return la->id < lb->id ? -1 : 1;
    if (la->pid != lb->pid) return la->pid < lb->pid ? -1 : 1;
    return 0;
}

static void handle_outputs_json(OverlayMirror *app, const char *arr) {
    const char *p = json_ws(arr);
    if (*p != '[') return;
    p = json_ws(p + 1);

    bool source_enabled = false;
    bool any_target_enabled = false;
    bool target_focused = false;

    while (*p && *p != ']') {
        p = json_ws(p);
        if (*p != '{') break;
        p = json_ws(p + 1);

        char name[MAX_NAME_LEN] = "";
        bool enabled = false;
        bool focused = false;

        while (*p && *p != '}') {
            char key[64];
            p = json_parse_str(p, key, sizeof(key));
            if (!p) return;
            p = json_ws(p);
            if (*p != ':') return;
            p++;
            if (strcmp(key, "name") == 0) {
                p = json_parse_str_or_null(p, name, sizeof(name));
            } else if (strcmp(key, "enabled") == 0) {
                p = json_parse_bool(p, &enabled);
            } else if (strcmp(key, "focused") == 0) {
                p = json_parse_bool(p, &focused);
            } else {
                p = json_skip_value(p, 0);
            }
            if (!p) return;
            p = json_ws(p);
            if (*p == ',') { p++; continue; }
            if (*p == '}') break;
            return;
        }
        if (*p != '}') return;
        p++;

        if (enabled && name[0]) {
            if (strcmp(name, app->source) == 0) source_enabled = true;
            if (find_target(app, name)) {
                any_target_enabled = true;
                if (focused) target_focused = true;
            }
        }

        p = json_ws(p);
        if (*p == ',') p++;
    }

    if (!source_enabled || !any_target_enabled) {
        app->running = false;
        return;
    }
    if (target_focused) {
        warp_focus_to_source(app, false);
    }
}

static void handle_layers_json(OverlayMirror *app, const char *arr) {
    ForeignLayer fl[MAX_TARGETS][MAX_FOREIGN_LAYERS];
    int n_fl[MAX_TARGETS];
    memset(n_fl, 0, sizeof(n_fl));

    const char *p = json_ws(arr);
    if (*p != '[') return;
    p = json_ws(p + 1);

    while (*p && *p != ']') {
        p = json_ws(p);
        if (*p != '{') break;
        p = json_ws(p + 1);

        char output[MAX_NAME_LEN] = "";
        char layer[32] = "";
        char ns[128] = "";
        int64_t id = 0;
        int64_t pid = 0;

        while (*p && *p != '}') {
            char key[64];
            p = json_parse_str(p, key, sizeof(key));
            if (!p) return;
            p = json_ws(p);
            if (*p != ':') return;
            p++;
            if (strcmp(key, "output") == 0) {
                p = json_parse_str_or_null(p, output, sizeof(output));
            } else if (strcmp(key, "layer") == 0) {
                p = json_parse_str_or_null(p, layer, sizeof(layer));
            } else if (strcmp(key, "namespace") == 0) {
                p = json_parse_str_or_null(p, ns, sizeof(ns));
            } else if (strcmp(key, "id") == 0) {
                p = json_parse_i64(p, &id);
            } else if (strcmp(key, "pid") == 0) {
                p = json_parse_i64(p, &pid);
            } else {
                p = json_skip_value(p, 0);
            }
            if (!p) return;
            p = json_ws(p);
            if (*p == ',') { p++; continue; }
            if (*p == '}') break;
            return;
        }
        if (*p != '}') return;
        p++;

        if (strcmp(layer, "overlay") == 0 && strcmp(ns, "bmc-mirror") != 0) {
            for (int ti = 0; ti < app->n_targets; ti++) {
                if (app->targets[ti].active && strcmp(app->targets[ti].name, output) == 0) {
                    if (n_fl[ti] < MAX_FOREIGN_LAYERS) {
                        ForeignLayer *e = &fl[ti][n_fl[ti]++];
                        snprintf(e->ns, sizeof(e->ns), "%s", ns);
                        e->id = id;
                        e->pid = pid;
                    }
                    break;
                }
            }
        }

        p = json_ws(p);
        if (*p == ',') p++;
    }

    for (int ti = 0; ti < app->n_targets; ti++) {
        TargetSurf *st = &app->targets[ti];
        if (!st->active) continue;
        if (n_fl[ti] == 0) {
            st->foreign_sig[0] = '\0';
            continue;
        }
        qsort(fl[ti], (size_t)n_fl[ti], sizeof(ForeignLayer), cmp_foreign_layer);
        char sig[1024];
        size_t pos = 0;
        sig[0] = '\0';
        for (int k = 0; k < n_fl[ti] && pos + 1 < sizeof(sig); k++) {
            int w = snprintf(sig + pos, sizeof(sig) - pos, "%s:%" PRId64 ":%" PRId64 ";",
                             fl[ti][k].ns, fl[ti][k].id, fl[ti][k].pid);
            if (w > 0) pos += (size_t)w;
        }
        if (strcmp(sig, st->foreign_sig) != 0) {
            snprintf(st->foreign_sig, sizeof(st->foreign_sig), "%s", sig);
            create_target_surface(app, st);
        }
    }
}

static bool extract_event_and_data(const char *line, char *ev_out, size_t ev_cap,
                                   const char **data_start) {
    ev_out[0] = '\0';
    *data_start = NULL;
    const char *p = json_ws(line);
    if (*p != '{') return false;
    p = json_ws(p + 1);
    while (*p && *p != '}') {
        char key[64];
        p = json_parse_str(p, key, sizeof(key));
        if (!p) return false;
        p = json_ws(p);
        if (*p != ':') return false;
        p = json_ws(p + 1);
        if (strcmp(key, "event") == 0) {
            p = json_parse_str(p, ev_out, ev_cap);
        } else if (strcmp(key, "data") == 0) {
            *data_start = p;
            p = json_skip_value(p, 0);
        } else {
            p = json_skip_value(p, 0);
        }
        if (!p) return false;
        p = json_ws(p);
        if (*p == ',') { p++; continue; }
        if (*p == '}') break;
        return false;
    }
    return ev_out[0] != '\0' && *data_start != NULL;
}

static void start_subscribe(OverlayMirror *app) {
    int pfd[2];
    if (pipe2(pfd, O_NONBLOCK | O_CLOEXEC) < 0) return;
    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return;
    }
    if (pid == 0) {
        signal(SIGINT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > 2) close(devnull);
        }
        dup2(pfd[1], STDOUT_FILENO);
        close(pfd[0]);
        close(pfd[1]);
        char *argv[] = { "umbriel", "subscribe", "outputs,layers", NULL };
        execvp("umbriel", argv);
        _exit(127);
    }
    close(pfd[1]);
    app->sub_pid = pid;
    app->sub_fd = pfd[0];
}

/* ---------- Cleanup & Run ---------- */

static void app_cleanup(OverlayMirror *app) {
    if (app->sub_pid > 0) {
        kill(app->sub_pid, SIGTERM);
        for (int i = 0; i < 50; i++) {
            int st = 0;
            pid_t w = waitpid(app->sub_pid, &st, WNOHANG);
            if (w == app->sub_pid || w < 0) { app->sub_pid = 0; break; }
            sleep_ms(10);
        }
        if (app->sub_pid > 0) {
            kill(app->sub_pid, SIGKILL);
            waitpid(app->sub_pid, NULL, 0);
            app->sub_pid = 0;
        }
    }
    if (app->sub_fd >= 0) {
        close(app->sub_fd);
        app->sub_fd = -1;
    }

    if (app->wl.fd >= 0 && !app->wl.dead) {
        if (app->frame) { wl_send_empty(&app->wl, app->frame, 0); app->frame = 0; }
        if (app->session) { wl_send_empty(&app->wl, app->session, 1); app->session = 0; }
        if (app->capture_src) { wl_send_empty(&app->wl, app->capture_src, 0); app->capture_src = 0; }
        for (int i = 0; i < app->n_targets; i++) {
            destroy_target_surface(app, &app->targets[i]);
        }
        if (app->black_buf) { wl_send_empty(&app->wl, app->black_buf, 0); app->black_buf = 0; }
        if (app->black_pool) { wl_send_empty(&app->wl, app->black_pool, 1); app->black_pool = 0; }
    }
    free_buffers(app);
    if (app->gbm_open) {
        gbm_close(&app->gbm);
        app->gbm_open = false;
    }
    if (app->black_fd >= 0) {
        close(app->black_fd);
        app->black_fd = -1;
    }
    wl_close(&app->wl);

    for (int i = 0; i < app->n_isolated; i++) {
        umbriel_unset_pos(app->isolated[i]);
    }
    app->n_isolated = 0;
    {
        char *argv_ff[] = { "umbriel", "config", "unset", "input.cursor.follows_focus", NULL };
        run_umbriel(argv_ff, NULL, 0);
    }

    MirrorState cur;
    if (read_state(app->state_path, &cur) && cur.pid == getpid()) {
        unlink(app->state_path);
    }
}

static bool write_state_file(const OverlayMirror *app) {
    mkdir_p_parent(app->state_path);
    char tmp[PATH_MAX + 8];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp", app->state_path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return false;
    FILE *f = fopen(tmp, "w");
    if (!f) return false;
    fprintf(f, "%ld\t%s\t", (long)getpid(), app->source);
    bool first = true;
    for (int i = 0; i < app->n_targets; i++) {
        if (!app->targets[i].active) continue;
        fprintf(f, "%s%s", first ? "" : ",", app->targets[i].name);
        first = false;
    }
    fprintf(f, "\n");
    fclose(f);
    return rename(tmp, app->state_path) == 0;
}

static int app_run(OverlayMirror *app, char *const req_targets[], int n_req_targets) {
    if (!wl_connect(&app->wl, app)) {
        fprintf(stderr, "Failed to connect to Wayland display\n");
        return 1;
    }

    app->reg_oid = wl_new_id(&app->wl, on_registry, NULL);
    wl_send_u32(&app->wl, 1, 1, app->reg_oid);
    wl_roundtrip(&app->wl);
    wl_roundtrip(&app->wl);

    if (!app->g_compositor || !app->g_layer_shell || !app->g_viewporter ||
        !app->g_cap_src_mgr || !app->g_cap_mgr) {
        fprintf(stderr, "Missing required Wayland globals\n");
        return 1;
    }
    if (!find_output_oid(app, app->source)) {
        fprintf(stderr, "Source output not found: %s\n", app->source);
        return 1;
    }

    app->n_targets = 0;
    for (int i = 0; i < n_req_targets && app->n_targets < MAX_TARGETS; i++) {
        if (strcmp(req_targets[i], app->source) == 0) continue;
        if (!find_output_oid(app, req_targets[i])) continue;
        if (find_target(app, req_targets[i])) continue;
        TargetSurf *st = &app->targets[app->n_targets++];
        memset(st, 0, sizeof(*st));
        st->active = true;
        snprintf(st->name, sizeof(st->name), "%s", req_targets[i]);
    }
    if (app->n_targets == 0) {
        fprintf(stderr, "No valid target outputs\n");
        return 1;
    }

    write_state_file(app);
    isolate_and_focus(app);

    for (int i = 0; i < app->n_targets; i++) {
        create_target_surface(app, &app->targets[i]);
    }
    wl_roundtrip(&app->wl);
    start_session(app);
    start_subscribe(app);

    char *sub_buf = NULL;
    size_t sub_len = 0, sub_cap = 0;
    char *latest_outputs = NULL;
    char *latest_layers = NULL;

    while (app->running && !app->wl.dead && !g_stop) {
        struct pollfd pfds[2];
        nfds_t nf = 0;
        pfds[nf].fd = app->wl.fd;
        pfds[nf].events = POLLIN;
        nf++;
        if (app->sub_fd >= 0) {
            pfds[nf].fd = app->sub_fd;
            pfds[nf].events = POLLIN;
            nf++;
        }

        int pr = poll(pfds, nf, 1000);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            wl_read_events(&app->wl);
        }
        if (nf > 1 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR))) {
            char chunk[16384];
            bool eof = false;
            for (;;) {
                ssize_t r = read(app->sub_fd, chunk, sizeof(chunk));
                if (r > 0) {
                    if (sub_len + (size_t)r + 1 > sub_cap) {
                        size_t ncap = sub_cap ? sub_cap * 2 : 32768;
                        while (ncap < sub_len + (size_t)r + 1) ncap *= 2;
                        char *nb = realloc(sub_buf, ncap);
                        if (!nb) break;
                        sub_buf = nb;
                        sub_cap = ncap;
                    }
                    memcpy(sub_buf + sub_len, chunk, (size_t)r);
                    sub_len += (size_t)r;
                    sub_buf[sub_len] = '\0';
                } else if (r == 0) {
                    eof = true;
                    break;
                } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
                    break;
                } else if (errno == EINTR) {
                    continue;
                } else {
                    eof = true;
                    break;
                }
            }
            if (eof) {
                close(app->sub_fd);
                app->sub_fd = -1;
            }
            if (sub_buf && sub_len > 0) {
                free(latest_outputs);
                free(latest_layers);
                latest_outputs = NULL;
                latest_layers = NULL;

                size_t pos = 0;
                char *nl;
                while ((nl = memchr(sub_buf + pos, '\n', sub_len - pos)) != NULL) {
                    *nl = '\0';
                    const char *line = sub_buf + pos;
                    char ev[32];
                    const char *data_start = NULL;
                    if (extract_event_and_data(line, ev, sizeof(ev), &data_start)) {
                        if (strcmp(ev, "outputs") == 0) {
                            free(latest_outputs);
                            latest_outputs = strdup(data_start);
                        } else if (strcmp(ev, "layers") == 0) {
                            free(latest_layers);
                            latest_layers = strdup(data_start);
                        }
                    }
                    pos = (size_t)(nl - sub_buf) + 1;
                }
                if (pos > 0) {
                    size_t rem = sub_len - pos;
                    if (rem > 0) memmove(sub_buf, sub_buf + pos, rem);
                    sub_len = rem;
                    sub_buf[sub_len] = '\0';
                }
                if (latest_outputs) {
                    handle_outputs_json(app, latest_outputs);
                    free(latest_outputs);
                    latest_outputs = NULL;
                }
                if (latest_layers && app->running) {
                    handle_layers_json(app, latest_layers);
                    free(latest_layers);
                    latest_layers = NULL;
                }
            }
        }
    }

    free(latest_outputs);
    free(latest_layers);
    free(sub_buf);
    return 0;
}

int main(int argc, char **argv) {
    const char *rt = getenv("XDG_RUNTIME_DIR");
    char default_state[PATH_MAX];
    snprintf(default_state, sizeof(default_state), "%s/bmc-mirror.state", (rt && rt[0]) ? rt : "/tmp");
    const char *state_path = default_state;

    bool stop_mode = false;
    char *pos[64];
    int n_pos = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--state") == 0 && i + 1 < argc) {
            state_path = argv[++i];
        } else if (strcmp(argv[i], "--stop") == 0) {
            stop_mode = true;
        } else if (n_pos < 64) {
            pos[n_pos++] = argv[i];
        }
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    if (stop_mode) {
        stop_existing(state_path, pos, n_pos, true);
        return 0;
    }

    if (n_pos < 2) {
        fprintf(stderr, "Usage: %s [--state PATH] <source> <target1> [target2...] | --stop [--state PATH] [monitors...]\n", argv[0]);
        return 1;
    }

    stop_existing(state_path, NULL, 0, false);

    OverlayMirror app;
    memset(&app, 0, sizeof(app));
    app.running = true;
    app.wl.fd = -1;
    app.gbm.fd = -1;
    app.black_fd = -1;
    app.sub_fd = -1;
    app.last_presented_idx = -1;
    for (int i = 0; i < N_BUFS; i++) app.buffers[i].fd = -1;
    snprintf(app.source, sizeof(app.source), "%s", pos[0]);
    snprintf(app.state_path, sizeof(app.state_path), "%s", state_path);

    int rc = app_run(&app, pos + 1, n_pos - 1);
    app_cleanup(&app);
    return rc;
}
