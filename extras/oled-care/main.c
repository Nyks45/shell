// caelestia-oled-care: smart targeted OLED static-element ("stale item") detection and dimming.
//
// Periodically takes a one-shot capture of the internal OLED panel using
// ext_image_copy_capture_v1 (no cursor painted, zero persistent screenshare session),
// mathematically inverts its own applied overlay alpha (so screenshots stay clean with
// no black no_screen_share box and zero feedback loop), detects bright static regions
// on a coarse 8x8-pixel grid, and draws a tiny viewporter-stretched premultiplied
// ARGB8888 overlay layer that softly dims only those static bright regions.
//
// - Triggers faster on static bright icons over moving video (e.g. TikTok/HUDs).
// - Triggers gently on completely static reading/coding screens.
// - Brightens instantly when content changes or the cursor hovers over a dimmed region.
// - Detaches its buffer (unmaps) whenever nothing is dimmed (0% idle GPU, direct scanout).
// - Exits cleanly on SIGTERM/SIGINT or stdin EOF when stdin is a pipe.

#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#include "ext-image-capture-source-v1-client-protocol.h"
#include "ext-image-copy-capture-v1-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "wlr-layer-shell-unstable-v1-client-protocol.h"

#define CELL_PX 8
#define SAMPLE_STEP 2
#define MTW 12
#define MTH 8
#define MAX_ALPHA_CLAMP 0.70f
#define UNMAP_EPS 0.008f
#define HOVER_INNER_R 9.0f
#define HOVER_OUTER_R 15.0f
#define FADE_INTERVAL_MS 50
#define CURSOR_POLL_MS 200
#define MOTION_HOLD_SEC 15.0f
#define PEAK_THRESHOLD 95.0f

// Configurable parameters (updated live via stdin JSON lines)
static float g_strength = 0.40f;
static float g_delay = 30.0f;
static float g_interval = 3.0f;
static char g_want_output[64] = "";
static bool g_verbose = false;

static volatile sig_atomic_t g_running = 1;

// Wayland globals
static struct wl_display* g_display = NULL;
static struct wl_registry* g_registry = NULL;
static struct wl_compositor* g_compositor = NULL;
static struct wl_shm* g_shm = NULL;
static struct wp_viewporter* g_viewporter = NULL;
static struct zwlr_layer_shell_v1* g_layer_shell = NULL;
static struct ext_output_image_capture_source_manager_v1* g_source_mgr = NULL;
static struct ext_image_copy_capture_manager_v1* g_capture_mgr = NULL;

struct output_info {
    struct wl_output* wl;
    uint32_t id;
    char name[64];
    int32_t width;
    int32_t height;
    int32_t scale;
    bool done;
};

#define MAX_OUTPUTS 8
static struct output_info g_outputs[MAX_OUTPUTS];
static int g_num_outputs = 0;
static struct output_info* g_target = NULL;

// Monitor logical position from Hyprland IPC (for cursorpos hover-to-reveal)
static double g_mon_x = 0.0;
static double g_mon_y = 0.0;
static bool g_mon_pos_known = false;

// Overlay state
static struct wl_surface* g_surface = NULL;
static struct wp_viewport* g_viewport = NULL;
static struct zwlr_layer_surface_v1* g_layer_surface = NULL;
static int32_t g_logical_w = 0;
static int32_t g_logical_h = 0;
static bool g_configured = false;
static bool g_overlay_mapped = false;
static bool g_frame_pending = false;

struct shm_buf {
    struct wl_buffer* wl;
    uint32_t* px;
    size_t size;
    int w;
    int h;
    uint32_t format;
    bool busy;
};

static struct shm_buf g_ov_buf[2];
static struct shm_buf g_cap_buf;

// Analysis grid (physical / CELL_PX)
static int g_gw = 0;
static int g_gh = 0;
static int g_gn = 0;
static bool g_have_prev = false;
static uint8_t* g_prev_r = NULL;
static uint8_t* g_prev_g = NULL;
static uint8_t* g_prev_b = NULL;
static uint8_t* g_prev_maxl = NULL;
static float* g_age = NULL;
static float* g_raw_target = NULL;
static float* g_despeckled = NULL;
static float* g_blur_tmp = NULL;
static float* g_feather_target = NULL;
static float* g_display_alpha = NULL;
static float* g_applied_alpha = NULL;
static uint8_t* g_changed = NULL;
static uint8_t* g_luma = NULL;
static float g_tile_motion_age[MTW * MTH];
static bool g_any_moving = false;
static bool g_has_dimmed = false;
static float g_last_reported_pct = -1.0f;
static bool g_last_reported_active = false;
static bool g_last_reported_moving = false;

// Cursor state (grid coordinates; negative if off-monitor / unknown)
static float g_cursor_gx = -1000.0f;
static float g_cursor_gy = -1000.0f;
static bool g_cursor_on_mon = false;

// One-shot capture state
struct capture_state {
    struct ext_image_capture_source_v1* source;
    struct ext_image_copy_capture_session_v1* session;
    struct ext_image_copy_capture_frame_v1* frame;
    int width;
    int height;
    uint32_t format;
    int best_rank;
    bool constraints_done;
    bool frame_done;
    bool failed;
    bool stopped;
};

static void on_sig(int sig) {
    (void)sig;
    g_running = 0;
}

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static int create_memfd(size_t size) {
    int fd = memfd_create("caelestia-oled-care", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    if (fd < 0)
        return -1;
    if (ftruncate(fd, (off_t)size) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void free_shm_buf(struct shm_buf* b) {
    if (b->wl) {
        wl_buffer_destroy(b->wl);
        b->wl = NULL;
    }
    if (b->px && b->px != MAP_FAILED) {
        munmap(b->px, b->size);
    }
    b->px = NULL;
    b->size = 0;
    b->w = 0;
    b->h = 0;
    b->format = 0;
    b->busy = false;
}

static void on_buf_release(void* data, struct wl_buffer* wl) {
    (void)wl;
    struct shm_buf* b = data;
    b->busy = false;
}

static const struct wl_buffer_listener buf_listener = {
    .release = on_buf_release,
};

static bool ensure_shm_buf(struct shm_buf* b, int w, int h, uint32_t format, bool track_release) {
    if (b->wl && b->w == w && b->h == h && b->format == format)
        return true;
    free_shm_buf(b);
    size_t stride = (size_t)w * 4u;
    size_t size = stride * (size_t)h;
    int fd = create_memfd(size);
    if (fd < 0)
        return false;
    void* map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        close(fd);
        return false;
    }
    struct wl_shm_pool* pool = wl_shm_create_pool(g_shm, fd, (int32_t)size);
    close(fd);
    if (!pool) {
        munmap(map, size);
        return false;
    }
    struct wl_buffer* wl = wl_shm_pool_create_buffer(pool, 0, w, h, (int32_t)stride, format);
    wl_shm_pool_destroy(pool);
    if (!wl) {
        munmap(map, size);
        return false;
    }
    b->wl = wl;
    b->px = map;
    b->size = size;
    b->w = w;
    b->h = h;
    b->format = format;
    b->busy = false;
    if (track_release)
        wl_buffer_add_listener(wl, &buf_listener, b);
    return true;
}

// --- Hyprland direct UNIX socket helpers (zero forks) ---

static char* hypr_query(const char* cmd, size_t max_len) {
    const char* rt = getenv("XDG_RUNTIME_DIR");
    const char* sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    if (!rt || !*rt || !sig || !*sig)
        return NULL;
    char path[256];
    int n = snprintf(path, sizeof path, "%s/hypr/%s/.socket.sock", rt, sig);
    if (n <= 0 || (size_t)n >= sizeof path)
        return NULL;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0)
        return NULL;
    struct timeval tv = {.tv_sec = 0, .tv_usec = 100000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof addr.sun_path) {
        close(fd);
        return NULL;
    }
    strcpy(addr.sun_path, path);
    if (connect(fd, (struct sockaddr*)&addr, sizeof addr) < 0) {
        close(fd);
        return NULL;
    }
    size_t clen = strlen(cmd);
    if (write(fd, cmd, clen) != (ssize_t)clen) {
        close(fd);
        return NULL;
    }
    char* buf = malloc(max_len);
    if (!buf) {
        close(fd);
        return NULL;
    }
    size_t total = 0;
    while (total + 1 < max_len) {
        ssize_t r = read(fd, buf + total, max_len - 1 - total);
        if (r <= 0)
            break;
        total += (size_t)r;
    }
    buf[total] = '\0';
    close(fd);
    return buf;
}

static void refresh_monitor_pos(void) {
    if (!g_target || !g_target->name[0])
        return;
    char* resp = hypr_query("j/monitors", 32768);
    if (!resp)
        return;
    char needle[96];
    snprintf(needle, sizeof needle, "\"name\": \"%s\"", g_target->name);
    char* pos = strstr(resp, needle);
    if (!pos) {
        snprintf(needle, sizeof needle, "\"name\":\"%s\"", g_target->name);
        pos = strstr(resp, needle);
    }
    if (pos) {
        char* xp = strstr(pos, "\"x\":");
        char* yp = strstr(pos, "\"y\":");
        if (xp && yp && xp - pos < 400 && yp - pos < 400) {
            g_mon_x = strtod(xp + 4, NULL);
            g_mon_y = strtod(yp + 4, NULL);
            g_mon_pos_known = true;
            if (g_verbose)
                fprintf(stderr, "[oled-care] monitor %s origin=(%.0f, %.0f)\n", g_target->name, g_mon_x, g_mon_y);
        }
    }
    free(resp);
}

static bool poll_cursor_pos(void) {
    if (!g_configured || g_logical_w <= 0 || g_logical_h <= 0 || g_gw <= 0 || g_gh <= 0)
        return false;
    char* resp = hypr_query("cursorpos", 128);
    if (!resp)
        return false;
    char* end = NULL;
    double cx = strtod(resp, &end);
    bool ok = false;
    if (end && *end == ',') {
        double cy = strtod(end + 1, NULL);
        double lx = cx - g_mon_x;
        double ly = cy - g_mon_y;
        bool on = (lx >= 0 && lx < g_logical_w && ly >= 0 && ly < g_logical_h);
        float ngx = on ? (float)(lx * (double)g_gw / (double)g_logical_w) : -1000.0f;
        float ngy = on ? (float)(ly * (double)g_gh / (double)g_logical_h) : -1000.0f;
        if (on != g_cursor_on_mon || fabsf(ngx - g_cursor_gx) > 0.75f || fabsf(ngy - g_cursor_gy) > 0.75f) {
            g_cursor_on_mon = on;
            g_cursor_gx = ngx;
            g_cursor_gy = ngy;
            ok = true;
        }
    }
    free(resp);
    return ok;
}

// --- Wayland output / registry / overlay listeners ---

static void out_geometry(void* data, struct wl_output* wl, int32_t x, int32_t y,
                         int32_t pw, int32_t ph, int32_t sub, const char* make,
                         const char* model, int32_t tr) {
    (void)data; (void)wl; (void)x; (void)y; (void)pw; (void)ph;
    (void)sub; (void)make; (void)model; (void)tr;
}

static void out_mode(void* data, struct wl_output* wl, uint32_t flags, int32_t w, int32_t h, int32_t r) {
    (void)wl; (void)r;
    struct output_info* o = data;
    if (flags & WL_OUTPUT_MODE_CURRENT) {
        o->width = w;
        o->height = h;
    }
}

static void out_done(void* data, struct wl_output* wl) {
    (void)wl;
    struct output_info* o = data;
    o->done = true;
}

static void out_scale(void* data, struct wl_output* wl, int32_t s) {
    (void)wl;
    struct output_info* o = data;
    o->scale = s;
}

static void out_name(void* data, struct wl_output* wl, const char* name) {
    (void)wl;
    struct output_info* o = data;
    snprintf(o->name, sizeof o->name, "%s", name ? name : "");
}

static void out_desc(void* data, struct wl_output* wl, const char* desc) {
    (void)data; (void)wl; (void)desc;
}

static const struct wl_output_listener output_listener = {
    .geometry = out_geometry,
    .mode = out_mode,
    .done = out_done,
    .scale = out_scale,
    .name = out_name,
    .description = out_desc,
};

static void reg_global(void* data, struct wl_registry* reg, uint32_t name, const char* iface, uint32_t ver) {
    (void)data;
    if (!strcmp(iface, wl_compositor_interface.name)) {
        g_compositor = wl_registry_bind(reg, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    } else if (!strcmp(iface, wl_shm_interface.name)) {
        g_shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    } else if (!strcmp(iface, wp_viewporter_interface.name)) {
        g_viewporter = wl_registry_bind(reg, name, &wp_viewporter_interface, 1);
    } else if (!strcmp(iface, zwlr_layer_shell_v1_interface.name)) {
        g_layer_shell = wl_registry_bind(reg, name, &zwlr_layer_shell_v1_interface, ver < 4 ? ver : 4);
    } else if (!strcmp(iface, ext_output_image_capture_source_manager_v1_interface.name)) {
        g_source_mgr = wl_registry_bind(reg, name, &ext_output_image_capture_source_manager_v1_interface, 1);
    } else if (!strcmp(iface, ext_image_copy_capture_manager_v1_interface.name)) {
        g_capture_mgr = wl_registry_bind(reg, name, &ext_image_copy_capture_manager_v1_interface, 1);
    } else if (!strcmp(iface, wl_output_interface.name) && g_num_outputs < MAX_OUTPUTS) {
        struct output_info* o = &g_outputs[g_num_outputs++];
        memset(o, 0, sizeof *o);
        o->id = name;
        o->scale = 1;
        o->wl = wl_registry_bind(reg, name, &wl_output_interface, ver < 4 ? ver : 4);
        wl_output_add_listener(o->wl, &output_listener, o);
    }
}

static void reg_remove(void* data, struct wl_registry* reg, uint32_t name) {
    (void)data; (void)reg;
    if (g_target && g_target->id == name) {
        g_running = 0;
    }
}

static const struct wl_registry_listener reg_listener = {
    .global = reg_global,
    .global_remove = reg_remove,
};

static void ls_configure(void* data, struct zwlr_layer_surface_v1* ls, uint32_t serial, uint32_t w, uint32_t h) {
    (void)data;
    zwlr_layer_surface_v1_ack_configure(ls, serial);
    if (w > 0 && h > 0) {
        bool changed = ((int32_t)w != g_logical_w || (int32_t)h != g_logical_h);
        g_logical_w = (int32_t)w;
        g_logical_h = (int32_t)h;
        wp_viewport_set_destination(g_viewport, g_logical_w, g_logical_h);
        if (changed)
            refresh_monitor_pos();
    }
    if (!g_configured) {
        g_configured = true;
        // Start unmapped (NULL buffer) so zero GPU work happens until something actually dims.
        wl_surface_attach(g_surface, NULL, 0, 0);
        wl_surface_commit(g_surface);
        g_overlay_mapped = false;
    }
}

static void ls_closed(void* data, struct zwlr_layer_surface_v1* ls) {
    (void)data; (void)ls;
    g_running = 0;
}

static const struct zwlr_layer_surface_v1_listener ls_listener = {
    .configure = ls_configure,
    .closed = ls_closed,
};

static void on_frame_done(void* data, struct wl_callback* cb, uint32_t time_ms) {
    (void)data; (void)time_ms;
    wl_callback_destroy(cb);
    g_frame_pending = false;
}

static const struct wl_callback_listener frame_listener = {
    .done = on_frame_done,
};

static bool setup_overlay(void) {
    g_surface = wl_compositor_create_surface(g_compositor);
    if (!g_surface)
        return false;
    // Empty input region: 100% click-through.
    struct wl_region* empty = wl_compositor_create_region(g_compositor);
    wl_surface_set_input_region(g_surface, empty);
    wl_region_destroy(empty);

    g_viewport = wp_viewporter_get_viewport(g_viewporter, g_surface);
    if (!g_viewport)
        return false;

    g_layer_surface = zwlr_layer_shell_v1_get_layer_surface(
        g_layer_shell, g_surface, g_target->wl, ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "caelestia-oled-care");
    if (!g_layer_surface)
        return false;
    zwlr_layer_surface_v1_add_listener(g_layer_surface, &ls_listener, NULL);
    zwlr_layer_surface_v1_set_anchor(g_layer_surface,
        ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    zwlr_layer_surface_v1_set_exclusive_zone(g_layer_surface, -1);
    zwlr_layer_surface_v1_set_keyboard_interactivity(g_layer_surface, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    zwlr_layer_surface_v1_set_size(g_layer_surface, 0, 0);
    wl_surface_commit(g_surface);

    while (g_running && !g_configured) {
        if (wl_display_dispatch(g_display) < 0)
            return false;
    }
    return g_configured;
}

// --- One-shot ext_image_copy_capture_v1 ---

static int shm_format_rank(uint32_t fmt) {
    switch (fmt) {
    case WL_SHM_FORMAT_XRGB8888: return 10;
    case WL_SHM_FORMAT_ARGB8888: return 9;
    case WL_SHM_FORMAT_XBGR8888: return 8;
    case WL_SHM_FORMAT_ABGR8888: return 7;
    case WL_SHM_FORMAT_XBGR2101010: return 4;
    case WL_SHM_FORMAT_ABGR2101010: return 3;
    case WL_SHM_FORMAT_XRGB2101010: return 2;
    case WL_SHM_FORMAT_ARGB2101010: return 1;
    default: return 0;
    }
}

static void cap_buf_size(void* data, struct ext_image_copy_capture_session_v1* s, uint32_t w, uint32_t h) {
    (void)s;
    struct capture_state* st = data;
    st->width = (int)w;
    st->height = (int)h;
}

static void cap_shm_format(void* data, struct ext_image_copy_capture_session_v1* s, uint32_t fmt) {
    (void)s;
    struct capture_state* st = data;
    int r = shm_format_rank(fmt);
    if (r > st->best_rank) {
        st->best_rank = r;
        st->format = fmt;
    }
}

static void cap_dmabuf_dev(void* data, struct ext_image_copy_capture_session_v1* s, struct wl_array* dev) {
    (void)data; (void)s; (void)dev;
}

static void cap_dmabuf_fmt(void* data, struct ext_image_copy_capture_session_v1* s, uint32_t fmt, struct wl_array* mods) {
    (void)data; (void)s; (void)fmt; (void)mods;
}

static void cap_done(void* data, struct ext_image_copy_capture_session_v1* s) {
    (void)s;
    struct capture_state* st = data;
    st->constraints_done = true;
}

static void cap_stopped(void* data, struct ext_image_copy_capture_session_v1* s) {
    (void)s;
    struct capture_state* st = data;
    st->stopped = true;
    st->constraints_done = true;
    st->frame_done = true;
}

static const struct ext_image_copy_capture_session_v1_listener cap_session_listener = {
    .buffer_size = cap_buf_size,
    .shm_format = cap_shm_format,
    .dmabuf_device = cap_dmabuf_dev,
    .dmabuf_format = cap_dmabuf_fmt,
    .done = cap_done,
    .stopped = cap_stopped,
};

static void cf_transform(void* data, struct ext_image_copy_capture_frame_v1* f, uint32_t tr) {
    (void)data; (void)f; (void)tr;
}

static void cf_damage(void* data, struct ext_image_copy_capture_frame_v1* f, int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)data; (void)f; (void)x; (void)y; (void)w; (void)h;
}

static void cf_pres_time(void* data, struct ext_image_copy_capture_frame_v1* f, uint32_t hi, uint32_t lo, uint32_t ns) {
    (void)data; (void)f; (void)hi; (void)lo; (void)ns;
}

static void cf_ready(void* data, struct ext_image_copy_capture_frame_v1* f) {
    (void)f;
    struct capture_state* st = data;
    st->frame_done = true;
}

static void cf_failed(void* data, struct ext_image_copy_capture_frame_v1* f, uint32_t reason) {
    (void)f; (void)reason;
    struct capture_state* st = data;
    st->failed = true;
    st->frame_done = true;
}

static const struct ext_image_copy_capture_frame_v1_listener cap_frame_listener = {
    .transform = cf_transform,
    .damage = cf_damage,
    .presentation_time = cf_pres_time,
    .ready = cf_ready,
    .failed = cf_failed,
};

static bool capture_one_frame(void) {
    struct capture_state st = {0};
    st.source = ext_output_image_capture_source_manager_v1_create_source(g_source_mgr, g_target->wl);
    if (!st.source)
        return false;
    // options = 0: do not paint cursor into captured frames.
    st.session = ext_image_copy_capture_manager_v1_create_session(g_capture_mgr, st.source, 0);
    if (!st.session) {
        ext_image_capture_source_v1_destroy(st.source);
        return false;
    }
    ext_image_copy_capture_session_v1_add_listener(st.session, &cap_session_listener, &st);

    bool ok = false;
    double deadline = now_sec() + 2.0;
    while (g_running && !st.constraints_done && now_sec() < deadline) {
        if (wl_display_dispatch(g_display) < 0)
            goto out;
    }
    if (!st.constraints_done || st.stopped || st.width <= 0 || st.height <= 0 || st.best_rank == 0) {
        if (g_verbose)
            fprintf(stderr, "[oled-care] capture constraints failed (done=%d stop=%d %dx%d rank=%d)\n",
                    st.constraints_done, st.stopped, st.width, st.height, st.best_rank);
        goto out;
    }
    if (!ensure_shm_buf(&g_cap_buf, st.width, st.height, st.format, false))
        goto out;

    st.frame = ext_image_copy_capture_session_v1_create_frame(st.session);
    if (!st.frame)
        goto out;
    ext_image_copy_capture_frame_v1_add_listener(st.frame, &cap_frame_listener, &st);
    ext_image_copy_capture_frame_v1_attach_buffer(st.frame, g_cap_buf.wl);
    ext_image_copy_capture_frame_v1_damage_buffer(st.frame, 0, 0, st.width, st.height);
    ext_image_copy_capture_frame_v1_capture(st.frame);
    wl_display_flush(g_display);

    deadline = now_sec() + 2.0;
    while (g_running && !st.frame_done && now_sec() < deadline) {
        if (wl_display_dispatch(g_display) < 0)
            goto out;
    }
    ok = st.frame_done && !st.failed && !st.stopped;
    if (!ok && g_verbose)
        fprintf(stderr, "[oled-care] capture frame failed (done=%d fail=%d stop=%d)\n",
                st.frame_done, st.failed, st.stopped);

out:
    if (st.frame)
        ext_image_copy_capture_frame_v1_destroy(st.frame);
    if (st.session)
        ext_image_copy_capture_session_v1_destroy(st.session);
    if (st.source)
        ext_image_capture_source_v1_destroy(st.source);
    wl_display_flush(g_display);
    return ok;
}

// --- Grid allocation & analysis ---

static void free_grid(void) {
    free(g_prev_r); g_prev_r = NULL;
    free(g_prev_g); g_prev_g = NULL;
    free(g_prev_b); g_prev_b = NULL;
    free(g_prev_maxl); g_prev_maxl = NULL;
    free(g_age); g_age = NULL;
    free(g_raw_target); g_raw_target = NULL;
    free(g_despeckled); g_despeckled = NULL;
    free(g_blur_tmp); g_blur_tmp = NULL;
    free(g_feather_target); g_feather_target = NULL;
    free(g_display_alpha); g_display_alpha = NULL;
    free(g_applied_alpha); g_applied_alpha = NULL;
    free(g_changed); g_changed = NULL;
    free(g_luma); g_luma = NULL;
    g_gw = g_gh = g_gn = 0;
    g_have_prev = false;
}

static bool ensure_grid(int w, int h) {
    int gw = (w + CELL_PX - 1) / CELL_PX;
    int gh = (h + CELL_PX - 1) / CELL_PX;
    if (gw == g_gw && gh == g_gh && g_age)
        return true;
    free_grid();
    free_shm_buf(&g_ov_buf[0]);
    free_shm_buf(&g_ov_buf[1]);
    g_gw = gw;
    g_gh = gh;
    g_gn = gw * gh;
    g_prev_r = calloc((size_t)g_gn, 1);
    g_prev_g = calloc((size_t)g_gn, 1);
    g_prev_b = calloc((size_t)g_gn, 1);
    g_prev_maxl = calloc((size_t)g_gn, 1);
    g_age = calloc((size_t)g_gn, sizeof(float));
    g_raw_target = calloc((size_t)g_gn, sizeof(float));
    g_despeckled = calloc((size_t)g_gn, sizeof(float));
    g_blur_tmp = calloc((size_t)g_gn, sizeof(float));
    g_feather_target = calloc((size_t)g_gn, sizeof(float));
    g_display_alpha = calloc((size_t)g_gn, sizeof(float));
    g_applied_alpha = calloc((size_t)g_gn, sizeof(float));
    g_changed = calloc((size_t)g_gn, 1);
    g_luma = calloc((size_t)g_gn, 1);
    for (int i = 0; i < MTW * MTH; i++)
        g_tile_motion_age[i] = 999.0f;
    if (!g_prev_r || !g_prev_g || !g_prev_b || !g_prev_maxl || !g_age ||
        !g_raw_target || !g_despeckled || !g_blur_tmp || !g_feather_target ||
        !g_display_alpha || !g_applied_alpha || !g_changed || !g_luma) {
        free_grid();
        return false;
    }
    return true;
}

static inline void unpack_rgb(uint32_t px, uint32_t fmt, uint8_t* r, uint8_t* g, uint8_t* b) {
    switch (fmt) {
    case WL_SHM_FORMAT_XRGB8888:
    case WL_SHM_FORMAT_ARGB8888:
        *r = (uint8_t)((px >> 16) & 0xFFu);
        *g = (uint8_t)((px >> 8) & 0xFFu);
        *b = (uint8_t)(px & 0xFFu);
        break;
    case WL_SHM_FORMAT_XBGR8888:
    case WL_SHM_FORMAT_ABGR8888:
        *r = (uint8_t)(px & 0xFFu);
        *g = (uint8_t)((px >> 8) & 0xFFu);
        *b = (uint8_t)((px >> 16) & 0xFFu);
        break;
    case WL_SHM_FORMAT_XBGR2101010:
    case WL_SHM_FORMAT_ABGR2101010:
        *r = (uint8_t)((px >> 2) & 0xFFu);
        *g = (uint8_t)((px >> 12) & 0xFFu);
        *b = (uint8_t)((px >> 22) & 0xFFu);
        break;
    case WL_SHM_FORMAT_XRGB2101010:
    case WL_SHM_FORMAT_ARGB2101010:
        *r = (uint8_t)((px >> 22) & 0xFFu);
        *g = (uint8_t)((px >> 12) & 0xFFu);
        *b = (uint8_t)((px >> 2) & 0xFFu);
        break;
    default:
        *r = *g = *b = 0;
        break;
    }
}

static void box_blur_sep(const float* src, float* tmp, float* dst, int w, int h, int rad) {
    float inv = 1.0f / (float)(rad * 2 + 1);
    for (int y = 0; y < h; y++) {
        const float* row = src + y * w;
        float* trow = tmp + y * w;
        float sum = 0.0f;
        for (int dx = -rad; dx <= rad; dx++) {
            int sx = dx < 0 ? 0 : (dx >= w ? w - 1 : dx);
            sum += row[sx];
        }
        trow[0] = sum * inv;
        for (int x = 1; x < w; x++) {
            int add_x = x + rad;
            int sub_x = x - rad - 1;
            if (add_x >= w) add_x = w - 1;
            if (sub_x < 0) sub_x = 0;
            sum += row[add_x] - row[sub_x];
            trow[x] = sum * inv;
        }
    }
    for (int x = 0; x < w; x++) {
        float sum = 0.0f;
        for (int dy = -rad; dy <= rad; dy++) {
            int sy = dy < 0 ? 0 : (dy >= h ? h - 1 : dy);
            sum += tmp[sy * w + x];
        }
        dst[x] = sum * inv;
        for (int y = 1; y < h; y++) {
            int add_y = y + rad;
            int sub_y = y - rad - 1;
            if (add_y >= h) add_y = h - 1;
            if (sub_y < 0) sub_y = 0;
            sum += tmp[add_y * w + x] - tmp[sub_y * w + x];
            dst[y * w + x] = sum * inv;
        }
    }
}

static void emit_status(float dimmed_pct, bool moving, bool active) {
    if (g_last_reported_pct >= 0.0f &&
        fabsf(dimmed_pct - g_last_reported_pct) < 0.2f &&
        moving == g_last_reported_moving &&
        active == g_last_reported_active) {
        return;
    }
    g_last_reported_pct = dimmed_pct;
    g_last_reported_moving = moving;
    g_last_reported_active = active;
    printf("{\"dimmedPct\":%.1f,\"moving\":%s,\"active\":%s}\n",
           dimmed_pct, moving ? "true" : "false", active ? "true" : "false");
    fflush(stdout);
}

static inline float sample_applied_alpha(int px, int py) {
    // Match GL bilinear filtering of the g_gw x g_gh overlay stretched over w x h
    float u = ((float)px + 0.5f) / (float)CELL_PX - 0.5f;
    float v = ((float)py + 0.5f) / (float)CELL_PX - 0.5f;
    int x0 = (int)floorf(u);
    int y0 = (int)floorf(v);
    float fx = u - (float)x0;
    float fy = v - (float)y0;
    int x1 = x0 + 1;
    int y1 = y0 + 1;
    if (x0 < 0) { x0 = 0; fx = 0.0f; }
    if (y0 < 0) { y0 = 0; fy = 0.0f; }
    if (x1 >= g_gw) x1 = g_gw - 1;
    if (y1 >= g_gh) y1 = g_gh - 1;
    if (x0 >= g_gw) x0 = g_gw - 1;
    if (y0 >= g_gh) y0 = g_gh - 1;
    float a00 = g_applied_alpha[y0 * g_gw + x0];
    float a10 = g_applied_alpha[y0 * g_gw + x1];
    float a01 = g_applied_alpha[y1 * g_gw + x0];
    float a11 = g_applied_alpha[y1 * g_gw + x1];
    float top = a00 + (a10 - a00) * fx;
    float bot = a01 + (a11 - a01) * fx;
    return clampf(top + (bot - top) * fy, 0.0f, MAX_ALPHA_CLAMP);
}

static void analyze_frame(float dt) {
    int w = g_cap_buf.w;
    int h = g_cap_buf.h;
    uint32_t fmt = g_cap_buf.format;
    const uint32_t* px = g_cap_buf.px;
    if (!ensure_grid(w, h))
        return;

    int tile_total[MTW * MTH] = {0};
    int tile_changed[MTW * MTH] = {0};

    for (int gy = 0; gy < g_gh; gy++) {
        int py0 = gy * CELL_PX;
        int py1 = py0 + CELL_PX;
        if (py1 > h) py1 = h;
        int ty = (gy * MTH) / g_gh;
        if (ty >= MTH) ty = MTH - 1;

        for (int gx = 0; gx < g_gw; gx++) {
            int px0 = gx * CELL_PX;
            int px1 = px0 + CELL_PX;
            if (px1 > w) px1 = w;
            int tx = (gx * MTW) / g_gw;
            if (tx >= MTW) tx = MTW - 1;

            int idx = gy * g_gw + gx;
            float cell_a = g_applied_alpha[idx];
            float sr = 0.0f, sg = 0.0f, sb = 0.0f;
            float maxp = 0.0f;
            uint32_t cnt = 0;
            for (int y = py0; y < py1; y += SAMPLE_STEP) {
                const uint32_t* row = px + (size_t)y * (size_t)w;
                for (int x = px0; x < px1; x += SAMPLE_STEP) {
                    uint8_t r, g, b;
                    unpack_rgb(row[x], fmt, &r, &g, &b);
                    float a = sample_applied_alpha(x, y);
                    if (a > cell_a)
                        cell_a = a;
                    float inv_a = 1.0f / (1.0f - a);
                    float rf = (float)r * inv_a;
                    float gf = (float)g * inv_a;
                    float bf = (float)b * inv_a;
                    if (rf > 255.0f) rf = 255.0f;
                    if (gf > 255.0f) gf = 255.0f;
                    if (bf > 255.0f) bf = 255.0f;
                    sr += rf;
                    sg += gf;
                    sb += bf;
                    float peak = rf > gf ? (rf > bf ? rf : bf) : (gf > bf ? gf : bf);
                    if (peak > maxp) maxp = peak;
                    cnt++;
                }
            }
            if (cnt == 0)
                continue;

            int mr = (int)(sr / (float)cnt + 0.5f);
            int mg = (int)(sg / (float)cnt + 0.5f);
            int mb = (int)(sb / (float)cnt + 0.5f);
            int ml = (int)(maxp + 0.5f);
            if (mr > 255) mr = 255;
            if (mg > 255) mg = 255;
            if (mb > 255) mb = 255;
            if (ml > 255) ml = 255;

            bool chg = false;
            if (g_have_prev) {
                int dr = abs(mr - (int)g_prev_r[idx]);
                int dg = abs(mg - (int)g_prev_g[idx]);
                int db = abs(mb - (int)g_prev_b[idx]);
                int dmax = dr > dg ? dr : dg;
                if (db > dmax) dmax = db;
                int dl = abs(ml - (int)g_prev_maxl[idx]);
                // Scale threshold slightly upward where we invert strong overlay alpha
                int tol_rgb = (cell_a > 0.08f) ? 18 : 12;
                int tol_l = (cell_a > 0.08f) ? 20 : 14;
                chg = (dmax > tol_rgb || dl > tol_l);
            }
            g_prev_r[idx] = (uint8_t)mr;
            g_prev_g[idx] = (uint8_t)mg;
            g_prev_b[idx] = (uint8_t)mb;
            g_prev_maxl[idx] = (uint8_t)ml;
            g_changed[idx] = chg ? 1 : 0;
            g_luma[idx] = (uint8_t)ml;

            int ti = ty * MTW + tx;
            tile_total[ti]++;
            if (chg)
                tile_changed[ti]++;
        }
    }

    if (!g_have_prev) {
        g_have_prev = true;
        return;
    }

    // Update macro-tile motion age (temporal hold avoids resetting context during video pauses/loops)
    bool tile_moving[MTW * MTH];
    g_any_moving = false;
    for (int i = 0; i < MTW * MTH; i++) {
        float frac = tile_total[i] > 0 ? (float)tile_changed[i] / (float)tile_total[i] : 0.0f;
        if (frac > 0.06f) {
            g_tile_motion_age[i] = 0.0f;
        } else {
            g_tile_motion_age[i] += dt;
        }
        tile_moving[i] = (g_tile_motion_age[i] <= MOTION_HOLD_SEC);
        if (tile_moving[i])
            g_any_moving = true;
    }

    // Expand 3x3 neighborhood for moving-context classification
    bool tile_ctx_moving[MTW * MTH];
    for (int ty = 0; ty < MTH; ty++) {
        for (int tx = 0; tx < MTW; tx++) {
            bool m = false;
            for (int dy = -1; dy <= 1 && !m; dy++) {
                int ny = ty + dy;
                if (ny < 0 || ny >= MTH) continue;
                for (int dx = -1; dx <= 1; dx++) {
                    int nx = tx + dx;
                    if (nx < 0 || nx >= MTW) continue;
                    if (tile_moving[ny * MTW + nx]) {
                        m = true;
                        break;
                    }
                }
            }
            tile_ctx_moving[ty * MTW + tx] = m;
        }
    }

    float active_delay = clampf(g_delay, 10.0f, 300.0f);
    float static_delay = fmaxf(active_delay * 3.0f, 90.0f);
    float max_strength = clampf(g_strength, 0.15f, MAX_ALPHA_CLAMP);

    for (int gy = 0; gy < g_gh; gy++) {
        int ty = (gy * MTH) / g_gh;
        if (ty >= MTH) ty = MTH - 1;
        for (int gx = 0; gx < g_gw; gx++) {
            int tx = (gx * MTW) / g_gw;
            if (tx >= MTW) tx = MTW - 1;
            int idx = gy * g_gw + gx;
            float luma = (float)g_luma[idx];

            if (g_changed[idx]) {
                g_age[idx] = 0.0f;
                g_raw_target[idx] = 0.0f;
                continue;
            }
            if (luma < PEAK_THRESHOLD) {
                g_age[idx] -= 2.0f * dt;
                if (g_age[idx] < 0.0f) g_age[idx] = 0.0f;
                g_raw_target[idx] = 0.0f;
                continue;
            }

            g_age[idx] += dt;
            bool mov = tile_ctx_moving[ty * MTW + tx];
            float onset;
            float ramp;
            float cap;
            if (mov) {
                onset = active_delay;
                ramp = 10.0f;
                cap = max_strength;
            } else if (g_any_moving) {
                onset = active_delay * 1.5f;
                ramp = 15.0f;
                cap = max_strength * 0.85f;
            } else {
                onset = static_delay;
                ramp = 30.0f;
                cap = max_strength * 0.75f;
            }
            if (g_age[idx] <= onset) {
                g_raw_target[idx] = 0.0f;
            } else {
                float progress = clampf((g_age[idx] - onset) / ramp, 0.0f, 1.0f);
                float lw = clampf((luma - PEAK_THRESHOLD) / 110.0f, 0.55f, 1.0f);
                g_raw_target[idx] = cap * lw * progress;
            }
        }
    }

    // Despeckle isolated 1-cell noise while preserving thin icon strokes and text
    for (int gy = 0; gy < g_gh; gy++) {
        for (int gx = 0; gx < g_gw; gx++) {
            int idx = gy * g_gw + gx;
            if (g_raw_target[idx] <= 0.0f) {
                g_despeckled[idx] = 0.0f;
                continue;
            }
            int neigh = 0;
            for (int dy = -1; dy <= 1; dy++) {
                int ny = gy + dy;
                if (ny < 0 || ny >= g_gh) continue;
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    int nx = gx + dx;
                    if (nx < 0 || nx >= g_gw) continue;
                    if (g_raw_target[ny * g_gw + nx] > 0.0f)
                        neigh++;
                }
            }
            g_despeckled[idx] = (neigh >= 1) ? g_raw_target[idx] : 0.0f;
        }
    }

    // 1-cell morphological dilation (reuse g_raw_target) + 1-pass radius-1 box blur for soft halo
    for (int gy = 0; gy < g_gh; gy++) {
        for (int gx = 0; gx < g_gw; gx++) {
            float m = 0.0f;
            for (int dy = -1; dy <= 1; dy++) {
                int ny = gy + dy;
                if (ny < 0 || ny >= g_gh) continue;
                for (int dx = -1; dx <= 1; dx++) {
                    int nx = gx + dx;
                    if (nx < 0 || nx >= g_gw) continue;
                    float v = g_despeckled[ny * g_gw + nx];
                    if (v > m) m = v;
                }
            }
            g_raw_target[gy * g_gw + gx] = m;
        }
    }
    box_blur_sep(g_raw_target, g_blur_tmp, g_feather_target, g_gw, g_gh, 1);

    // Peak preservation: keep full dim strength on small icons while feathering edges
    int dimmed_cells = 0;
    for (int i = 0; i < g_gn; i++) {
        float t = fmaxf(g_despeckled[i], g_feather_target[i]);
        if (t > max_strength) t = max_strength;
        if (t > MAX_ALPHA_CLAMP) t = MAX_ALPHA_CLAMP;
        g_feather_target[i] = t;
        if (t >= UNMAP_EPS)
            dimmed_cells++;
    }
    g_has_dimmed = (dimmed_cells > 0);
    float pct = (float)dimmed_cells * 100.0f / (float)g_gn;
    if (g_verbose)
        fprintf(stderr, "[oled-care] sample %dx%d fmt=0x%x moving=%d dimmed=%d (%.1f%%)\n",
                w, h, fmt, g_any_moving, dimmed_cells, pct);
    emit_status(pct, g_any_moving, g_has_dimmed);
}

// --- Overlay fade & commit ---

static bool step_overlay(void) {
    if (!g_configured || g_gn == 0 || g_frame_pending)
        return false;

    float max_a = 0.0f;
    bool animating = false;
    bool dirty = false;

    for (int gy = 0; gy < g_gh; gy++) {
        float dy = g_cursor_on_mon ? ((float)gy - g_cursor_gy) : 1000.0f;
        for (int gx = 0; gx < g_gw; gx++) {
            int idx = gy * g_gw + gx;
            float target = g_feather_target[idx];
            if (target > 0.0f && g_cursor_on_mon) {
                float dx = (float)gx - g_cursor_gx;
                float dist = sqrtf(dx * dx + dy * dy);
                if (dist <= HOVER_INNER_R) {
                    target = 0.0f;
                } else if (dist < HOVER_OUTER_R) {
                    target *= (dist - HOVER_INNER_R) / (HOVER_OUTER_R - HOVER_INNER_R);
                }
            }
            float cur = g_display_alpha[idx];
            float diff = target - cur;
            float next;
            if (fabsf(diff) <= 0.004f) {
                next = target;
            } else {
                // Fast reveal on change/hover, smooth dim on onset
                float step = (diff < 0.0f) ? 0.45f : 0.16f;
                next = cur + diff * step;
                if (fabsf(target - next) <= 0.004f)
                    next = target;
                else
                    animating = true;
            }
            g_display_alpha[idx] = next;
            if (next > max_a)
                max_a = next;
            if (fabsf(next - g_applied_alpha[idx]) > 0.003f)
                dirty = true;
        }
    }

    if (max_a < UNMAP_EPS) {
        if (g_overlay_mapped) {
            wl_surface_attach(g_surface, NULL, 0, 0);
            wl_surface_commit(g_surface);
            wl_display_flush(g_display);
            g_overlay_mapped = false;
            memset(g_applied_alpha, 0, (size_t)g_gn * sizeof(float));
            memset(g_display_alpha, 0, (size_t)g_gn * sizeof(float));
            if (g_verbose)
                fprintf(stderr, "[oled-care] overlay unmapped\n");
        }
        return false;
    }

    if (!dirty && g_overlay_mapped)
        return animating;

    struct shm_buf* buf = !g_ov_buf[0].busy ? &g_ov_buf[0] : (!g_ov_buf[1].busy ? &g_ov_buf[1] : NULL);
    if (!buf)
        return true;
    if (!ensure_shm_buf(buf, g_gw, g_gh, WL_SHM_FORMAT_ARGB8888, true))
        return false;

    for (int i = 0; i < g_gn; i++) {
        float a = clampf(g_display_alpha[i], 0.0f, MAX_ALPHA_CLAMP);
        uint32_t au = (uint32_t)(a * 255.0f + 0.5f);
        // Premultiplied black: RGB = 0, A = au
        buf->px[i] = au << 24;
        g_applied_alpha[i] = (float)au / 255.0f;
    }

    buf->busy = true;
    g_frame_pending = true;
    struct wl_callback* cb = wl_surface_frame(g_surface);
    wl_callback_add_listener(cb, &frame_listener, NULL);
    wl_surface_attach(g_surface, buf->wl, 0, 0);
    wl_surface_damage_buffer(g_surface, 0, 0, g_gw, g_gh);
    wl_surface_commit(g_surface);
    wl_display_flush(g_display);
    g_overlay_mapped = true;
    return animating;
}

// --- Live stdin JSON parameter updates ---

static void parse_json_float(const char* line, const char* key, float* out, float lo, float hi) {
    char pat[48];
    snprintf(pat, sizeof pat, "\"%s\"", key);
    const char* p = strstr(line, pat);
    if (!p) return;
    p = strchr(p + strlen(pat), ':');
    if (!p) return;
    p++;
    while (*p == ' ' || *p == '\t') p++;
    char* end = NULL;
    double v = strtod(p, &end);
    if (end && end != p)
        *out = clampf((float)v, lo, hi);
}

static char g_stdin_buf[1024];
static size_t g_stdin_len = 0;

static void handle_stdin(bool* stdin_open) {
    char tmp[256];
    ssize_t n = read(STDIN_FILENO, tmp, sizeof tmp);
    if (n == 0) {
        *stdin_open = false;
        g_running = 0;
        return;
    }
    if (n < 0) {
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
            *stdin_open = false;
            g_running = 0;
        }
        return;
    }
    for (ssize_t i = 0; i < n; i++) {
        char c = tmp[i];
        if (c == '\n') {
            g_stdin_buf[g_stdin_len] = '\0';
            if (g_stdin_len > 0) {
                parse_json_float(g_stdin_buf, "strength", &g_strength, 0.15f, MAX_ALPHA_CLAMP);
                parse_json_float(g_stdin_buf, "delay", &g_delay, 10.0f, 300.0f);
                parse_json_float(g_stdin_buf, "interval", &g_interval, 2.0f, 15.0f);
                if (g_verbose)
                    fprintf(stderr, "[oled-care] updated config: strength=%.2f delay=%.0f interval=%.1f\n",
                            g_strength, g_delay, g_interval);
            }
            g_stdin_len = 0;
        } else if (g_stdin_len + 1 < sizeof g_stdin_buf) {
            g_stdin_buf[g_stdin_len++] = c;
        }
    }
}

static void pick_target_output(void) {
    if (g_want_output[0]) {
        for (int i = 0; i < g_num_outputs; i++) {
            if (!strcmp(g_outputs[i].name, g_want_output)) {
                g_target = &g_outputs[i];
                return;
            }
        }
    }
    for (int i = 0; i < g_num_outputs; i++) {
        if (!strncmp(g_outputs[i].name, "eDP", 3) ||
            !strncmp(g_outputs[i].name, "LVDS", 4) ||
            !strncmp(g_outputs[i].name, "DSI", 3)) {
            g_target = &g_outputs[i];
            return;
        }
    }
    if (g_num_outputs > 0)
        g_target = &g_outputs[0];
}

int main(int argc, char** argv) {
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--strength") && i + 1 < argc) {
            g_strength = clampf((float)atof(argv[++i]), 0.15f, MAX_ALPHA_CLAMP);
        } else if (!strcmp(argv[i], "--delay") && i + 1 < argc) {
            g_delay = clampf((float)atof(argv[++i]), 10.0f, 300.0f);
        } else if (!strcmp(argv[i], "--interval") && i + 1 < argc) {
            g_interval = clampf((float)atof(argv[++i]), 2.0f, 15.0f);
        } else if (!strcmp(argv[i], "--output") && i + 1 < argc) {
            snprintf(g_want_output, sizeof g_want_output, "%s", argv[++i]);
        } else if (!strcmp(argv[i], "--verbose")) {
            g_verbose = true;
        }
    }

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);
    signal(SIGPIPE, SIG_IGN);

    bool watch_stdin = !isatty(STDIN_FILENO);
    if (watch_stdin) {
        int fl = fcntl(STDIN_FILENO, F_GETFL, 0);
        if (fl >= 0)
            fcntl(STDIN_FILENO, F_SETFL, fl | O_NONBLOCK);
    }

    g_display = wl_display_connect(NULL);
    if (!g_display) {
        fprintf(stderr, "[oled-care] cannot connect to Wayland display\n");
        return 1;
    }
    g_registry = wl_display_get_registry(g_display);
    wl_registry_add_listener(g_registry, &reg_listener, NULL);
    wl_display_roundtrip(g_display);
    wl_display_roundtrip(g_display);

    if (!g_compositor || !g_shm || !g_viewporter || !g_layer_shell || !g_source_mgr || !g_capture_mgr) {
        fprintf(stderr, "[oled-care] missing required Wayland globals (comp=%d shm=%d vp=%d ls=%d src=%d cap=%d)\n",
                !!g_compositor, !!g_shm, !!g_viewporter, !!g_layer_shell, !!g_source_mgr, !!g_capture_mgr);
        return 1;
    }

    pick_target_output();
    if (!g_target) {
        fprintf(stderr, "[oled-care] no Wayland output found\n");
        return 1;
    }
    if (g_verbose)
        fprintf(stderr, "[oled-care] targeting %s (%dx%d) strength=%.2f delay=%.0fs interval=%.1fs\n",
                g_target->name, g_target->width, g_target->height, g_strength, g_delay, g_interval);

    if (!setup_overlay()) {
        fprintf(stderr, "[oled-care] failed to set up overlay surface\n");
        return 1;
    }
    if (!g_mon_pos_known)
        refresh_monitor_pos();

    double next_sample = now_sec() + 0.5;
    double last_sample = 0.0;
    double next_cursor = 0.0;
    double next_fade = 0.0;
    bool animating = false;

    while (g_running) {
        double t = now_sec();

        if (t >= next_sample) {
            float dt = last_sample > 0.0 ? (float)(t - last_sample) : g_interval;
            if (dt < 0.5f) dt = 0.5f;
            if (dt > 30.0f) dt = 30.0f;
            if (capture_one_frame()) {
                last_sample = t;
                analyze_frame(dt);
                if (g_has_dimmed || g_overlay_mapped) {
                    poll_cursor_pos();
                    animating = step_overlay();
                    next_cursor = now_sec() + CURSOR_POLL_MS * 0.001;
                    next_fade = animating ? now_sec() + FADE_INTERVAL_MS * 0.001 : 0.0;
                }
            }
            next_sample = now_sec() + g_interval;
            t = now_sec();
        }

        if (g_has_dimmed && t >= next_cursor) {
            if (poll_cursor_pos()) {
                animating = step_overlay();
                if (animating)
                    next_fade = t + FADE_INTERVAL_MS * 0.001;
            }
            next_cursor = t + CURSOR_POLL_MS * 0.001;
        }

        if (animating && next_fade > 0.0 && t >= next_fade) {
            animating = step_overlay();
            next_fade = animating ? t + FADE_INTERVAL_MS * 0.001 : 0.0;
        }

        double wake = next_sample;
        if (g_has_dimmed && next_cursor > 0.0 && next_cursor < wake)
            wake = next_cursor;
        if (animating && next_fade > 0.0 && next_fade < wake)
            wake = next_fade;
        int wait_ms = (int)((wake - now_sec()) * 1000.0);
        if (wait_ms < 5) wait_ms = 5;
        if (wait_ms > 5000) wait_ms = 5000;

        wl_display_flush(g_display);
        struct pollfd fds[2];
        int nfds = 0;
        fds[nfds].fd = wl_display_get_fd(g_display);
        fds[nfds].events = POLLIN;
        nfds++;
        int stdin_idx = -1;
        if (watch_stdin) {
            stdin_idx = nfds;
            fds[nfds].fd = STDIN_FILENO;
            fds[nfds].events = POLLIN;
            nfds++;
        }

        int pr = poll(fds, (nfds_t)nfds, wait_ms);
        if (pr < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (stdin_idx >= 0 && (fds[stdin_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            handle_stdin(&watch_stdin);
        }
        if (fds[0].revents & POLLIN) {
            if (wl_display_dispatch(g_display) < 0)
                break;
        } else if (fds[0].revents & (POLLHUP | POLLERR)) {
            break;
        }
    }

    // Clean teardown: detach buffer and destroy overlay
    if (g_surface && g_overlay_mapped) {
        wl_surface_attach(g_surface, NULL, 0, 0);
        wl_surface_commit(g_surface);
        wl_display_flush(g_display);
    }
    free_shm_buf(&g_ov_buf[0]);
    free_shm_buf(&g_ov_buf[1]);
    free_shm_buf(&g_cap_buf);
    free_grid();
    if (g_layer_surface) zwlr_layer_surface_v1_destroy(g_layer_surface);
    if (g_viewport) wp_viewport_destroy(g_viewport);
    if (g_surface) wl_surface_destroy(g_surface);
    if (g_capture_mgr) ext_image_copy_capture_manager_v1_destroy(g_capture_mgr);
    if (g_source_mgr) ext_output_image_capture_source_manager_v1_destroy(g_source_mgr);
    if (g_layer_shell) zwlr_layer_shell_v1_destroy(g_layer_shell);
    if (g_viewporter) wp_viewporter_destroy(g_viewporter);
    if (g_shm) wl_shm_destroy(g_shm);
    if (g_compositor) wl_compositor_destroy(g_compositor);
    for (int i = 0; i < g_num_outputs; i++) {
        if (g_outputs[i].wl) wl_output_destroy(g_outputs[i].wl);
    }
    if (g_registry) wl_registry_destroy(g_registry);
    wl_display_flush(g_display);
    wl_display_disconnect(g_display);
    return 0;
}
