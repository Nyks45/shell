// caelestia-oled-care: smart targeted OLED static-element ("stale item") detection and dimming.
//
// Periodically takes a one-shot capture of the internal OLED panel using
// ext_image_copy_capture_v1 (no cursor painted, zero persistent screenshare session),
// mathematically inverts its own applied overlay alpha using the exact frame presented
// by the compositor, detects bright static regions on a 4x4 analysis grid, and composites
// a 2x2 luminance-guided premultiplied ARGB8888 overlay layer that softly and precisely
// dims only bright static strokes (no blocky halos, no bleed onto dark greys or video).
//
// - Smoothstep luminance gating keeps dark-grey UI untouched while protecting bright icons.
// - Calm 3-tier static aging with slow continuous fade-in avoids distracting shifts.
// - Anti-flicker change hysteresis suppresses shimmer on dimmed elements.
// - Cursor dwell hover-reveal avoids spotlight trails when moving the pointer across the screen.
// - Hyprland Socket2 integration clears stale dim state immediately on workspace/monitor switches.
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

#define OV_PX 2
#define CELL_PX 4
#define MTW 16
#define MTH 10
#define PEAK_LOW 85.0f
#define PEAK_HIGH 200.0f
#define MAX_ALPHA_CLAMP 0.70f
#define UNMAP_EPS 0.008f
#define HOVER_INNER_R 10.0f
#define HOVER_OUTER_R 18.0f
#define HOVER_MOVE_RESET_R 6.0f
#define HOVER_DWELL_SEC 0.12
#define DIM_RATE_PER_SEC 0.025f
#define REVEAL_CHANGE_RATE 1.8f
#define REVEAL_HOVER_RATE 1.2f
#define FAST_FADE_MS 33
#define SLOW_FADE_MS 160
#define CURSOR_ACTIVE_MS 100
#define CURSOR_IDLE_MS 450
#define CURSOR_IDLE_AFTER_SEC 1.5
#define MOTION_HOLD_SEC 15.0f
#define FRAME_PENDING_TIMEOUT_SEC 0.5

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

// Hyprland Socket2 event stream (non-blocking)
static int g_s2_fd = -1;
static char g_s2_buf[2048];
static size_t g_s2_len = 0;

// Overlay state
static struct wl_surface* g_surface = NULL;
static struct wp_viewport* g_viewport = NULL;
static struct zwlr_layer_surface_v1* g_layer_surface = NULL;
static int32_t g_logical_w = 0;
static int32_t g_logical_h = 0;
static bool g_configured = false;
static bool g_configuring = false;
static bool g_overlay_mapped = false;
static bool g_frame_pending = false;
static double g_frame_pending_since = 0.0;
static double g_last_step_t = 0.0;

// Previous commit damage bounding boxes (overlay buffer coords)
static bool g_prev_dmg_valid = false;
static int g_prev_dmg_x0 = 0;
static int g_prev_dmg_y0 = 0;
static int g_prev_dmg_x1 = 0;
static int g_prev_dmg_y1 = 0;

static bool g_pending_dmg_valid = false;
static int g_pending_dmg_x0 = 0;
static int g_pending_dmg_y0 = 0;
static int g_pending_dmg_x1 = 0;
static int g_pending_dmg_y1 = 0;

static bool g_applied_dmg_valid = false;
static int g_applied_dmg_x0 = 0;
static int g_applied_dmg_y0 = 0;
static int g_applied_dmg_x1 = 0;
static int g_applied_dmg_y1 = 0;

struct shm_buf {
    struct wl_buffer* wl;
    uint32_t* px;
    size_t size;
    int w;
    int h;
    uint32_t format;
    bool busy;
    bool prev_dmg_valid;
    int prev_dmg_x0;
    int prev_dmg_y0;
    int prev_dmg_x1;
    int prev_dmg_y1;
};

static struct shm_buf g_ov_buf[2];
static struct shm_buf g_cap_buf;

// Dual-resolution grids:
// - Overlay grid (2x2 physical px): g_ow x g_oh = g_on
// - Analysis grid (4x4 physical px): g_gw x g_gh = g_gn
static int g_ow = 0;
static int g_oh = 0;
static int g_on = 0;
static int g_gw = 0;
static int g_gh = 0;
static int g_gn = 0;

static bool g_have_prev = false;
static bool g_lw2_updated = false;
static uint8_t* g_lw2 = NULL;
static uint8_t* g_applied_alpha = NULL;
static uint8_t* g_pending_alpha = NULL;

static uint8_t* g_ref_r = NULL;
static uint8_t* g_ref_g = NULL;
static uint8_t* g_ref_b = NULL;
static uint8_t* g_ref_peak = NULL;
static uint8_t* g_cell_peak = NULL;
static uint8_t* g_changed = NULL;
static uint8_t* g_chg_streak = NULL;

static float* g_age = NULL;
static float* g_raw_target = NULL;
static float* g_despeckled = NULL;
static float* g_blur_tmp = NULL;
static float* g_mat_target = NULL;
static float* g_display_mat = NULL;
static float* g_rendered_mat = NULL;

static float g_tile_motion_age[MTW * MTH];
static uint8_t g_tile_motion_streak[MTW * MTH];
static bool g_any_moving = false;
static bool g_has_dimmed = false;
static float g_last_reported_pct = -1.0f;
static bool g_last_reported_active = false;
static bool g_last_reported_moving = false;

// Cursor state (4x4 analysis grid coordinates; negative if off-monitor / unknown)
static float g_cursor_gx = -1000.0f;
static float g_cursor_gy = -1000.0f;
static bool g_cursor_on_mon = false;
static double g_cursor_last_move_t = 0.0;
static float g_cursor_anchor_gx = -1000.0f;
static float g_cursor_anchor_gy = -1000.0f;
static double g_cursor_anchor_t = 0.0;
static bool g_cursor_settled = false;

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

static inline float clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float smoothstepf(float e0, float e1, float x) {
    float t = clampf((x - e0) / (e1 - e0), 0.0f, 1.0f);
    return t * t * (3.0f - 2.0f * t);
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
    b->prev_dmg_valid = false;
    b->prev_dmg_x0 = b->prev_dmg_y0 = b->prev_dmg_x1 = b->prev_dmg_y1 = 0;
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

static int hypr_socket_path(const char* name, char* out, size_t out_sz) {
    const char* rt = getenv("XDG_RUNTIME_DIR");
    const char* sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
    if (!rt || !*rt || !sig || !*sig)
        return -1;
    int n = snprintf(out, out_sz, "%s/hypr/%s/%s", rt, sig, name);
    if (n <= 0 || (size_t)n >= out_sz)
        return -1;
    return 0;
}

static char* hypr_query(const char* cmd, size_t max_len) {
    char path[256];
    if (hypr_socket_path(".socket.sock", path, sizeof path) < 0)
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

static int hypr_open_socket2(void) {
    char path[256];
    if (hypr_socket_path(".socket2.sock", path, sizeof path) < 0)
        return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0)
        return -1;
    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof addr.sun_path) {
        close(fd);
        return -1;
    }
    strcpy(addr.sun_path, path);
    if (connect(fd, (struct sockaddr*)&addr, sizeof addr) < 0) {
        if (errno != EINPROGRESS) {
            close(fd);
            return -1;
        }
    }
    return fd;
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

static bool poll_cursor_pos(double now) {
    if (g_logical_w <= 0 || g_logical_h <= 0 || g_gw <= 0 || g_gh <= 0)
        return false;
    char* resp = hypr_query("cursorpos", 128);
    if (!resp)
        return false;
    char* end = NULL;
    double cx = strtod(resp, &end);
    bool changed = false;
    if (end && *end == ',') {
        double cy = strtod(end + 1, NULL);
        double lx = cx - g_mon_x;
        double ly = cy - g_mon_y;
        bool on = (lx >= 0 && lx < g_logical_w && ly >= 0 && ly < g_logical_h);
        float ngx = on ? (float)(lx * (double)g_gw / (double)g_logical_w) : -1000.0f;
        float ngy = on ? (float)(ly * (double)g_gh / (double)g_logical_h) : -1000.0f;

        if (on != g_cursor_on_mon) {
            g_cursor_on_mon = on;
            g_cursor_gx = ngx;
            g_cursor_gy = ngy;
            g_cursor_anchor_gx = ngx;
            g_cursor_anchor_gy = ngy;
            g_cursor_anchor_t = now;
            g_cursor_last_move_t = now;
            g_cursor_settled = false;
            changed = true;
        } else if (on) {
            float mdx = ngx - g_cursor_gx;
            float mdy = ngy - g_cursor_gy;
            if (fabsf(mdx) > 0.75f || fabsf(mdy) > 0.75f) {
                g_cursor_gx = ngx;
                g_cursor_gy = ngy;
                g_cursor_last_move_t = now;
                float adx = ngx - g_cursor_anchor_gx;
                float ady = ngy - g_cursor_anchor_gy;
                if (adx * adx + ady * ady > HOVER_MOVE_RESET_R * HOVER_MOVE_RESET_R) {
                    g_cursor_anchor_gx = ngx;
                    g_cursor_anchor_gy = ngy;
                    g_cursor_anchor_t = now;
                    if (g_cursor_settled) {
                        g_cursor_settled = false;
                        changed = true;
                    }
                }
            }
            if (!g_cursor_settled && (now - g_cursor_anchor_t) >= HOVER_DWELL_SEC) {
                g_cursor_settled = true;
                changed = true;
            }
        }
    }
    free(resp);
    return changed;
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
    g_configured = true;
    g_configuring = false;
}

static void ls_closed(void* data, struct zwlr_layer_surface_v1* ls) {
    (void)data; (void)ls;
    g_running = 0;
}

static const struct zwlr_layer_surface_v1_listener ls_listener = {
    .configure = ls_configure,
    .closed = ls_closed,
};

static void commit_pending_to_applied(void) {
    if (!g_applied_alpha || !g_pending_alpha || g_ow <= 0 || g_oh <= 0)
        return;
    if (g_applied_dmg_valid || g_pending_dmg_valid) {
        int y0 = g_oh, y1 = -1;
        if (g_applied_dmg_valid) {
            if (g_applied_dmg_y0 < y0) y0 = g_applied_dmg_y0;
            if (g_applied_dmg_y1 > y1) y1 = g_applied_dmg_y1;
        }
        if (g_pending_dmg_valid) {
            if (g_pending_dmg_y0 < y0) y0 = g_pending_dmg_y0;
            if (g_pending_dmg_y1 > y1) y1 = g_pending_dmg_y1;
        }
        if (y0 < 0) y0 = 0;
        if (y1 >= g_oh) y1 = g_oh - 1;
        if (y1 >= y0) {
            size_t off = (size_t)y0 * (size_t)g_ow;
            size_t len = (size_t)(y1 - y0 + 1) * (size_t)g_ow;
            memcpy(g_applied_alpha + off, g_pending_alpha + off, len);
        }
    }
    g_applied_dmg_valid = g_pending_dmg_valid;
    g_applied_dmg_x0 = g_pending_dmg_x0;
    g_applied_dmg_y0 = g_pending_dmg_y0;
    g_applied_dmg_x1 = g_pending_dmg_x1;
    g_applied_dmg_y1 = g_pending_dmg_y1;
}

static void on_frame_done(void* data, struct wl_callback* cb, uint32_t time_ms) {
    (void)data; (void)time_ms;
    wl_callback_destroy(cb);
    if (g_frame_pending)
        commit_pending_to_applied();
    g_frame_pending = false;
}

static const struct wl_callback_listener frame_listener = {
    .done = on_frame_done,
};

static void request_layer_configure(void) {
    if (!g_surface || !g_layer_surface || g_configuring || g_configured)
        return;
    // Empty input region: 100% click-through.
    struct wl_region* empty = wl_compositor_create_region(g_compositor);
    wl_surface_set_input_region(g_surface, empty);
    wl_region_destroy(empty);

    zwlr_layer_surface_v1_set_anchor(g_layer_surface,
        ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP | ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM |
        ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT | ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT);
    zwlr_layer_surface_v1_set_exclusive_zone(g_layer_surface, -1);
    zwlr_layer_surface_v1_set_keyboard_interactivity(g_layer_surface, ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE);
    zwlr_layer_surface_v1_set_size(g_layer_surface, 0, 0);
    // Bufferless commit: per wlr-layer-shell-unstable-v1, required before mapping or re-mapping.
    wl_surface_commit(g_surface);
    wl_display_flush(g_display);
    g_configuring = true;
}

static bool setup_overlay(void) {
    g_surface = wl_compositor_create_surface(g_compositor);
    if (!g_surface)
        return false;

    g_viewport = wp_viewporter_get_viewport(g_viewporter, g_surface);
    if (!g_viewport)
        return false;

    g_layer_surface = zwlr_layer_shell_v1_get_layer_surface(
        g_layer_shell, g_surface, g_target->wl, ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY, "caelestia-oled-care");
    if (!g_layer_surface)
        return false;
    zwlr_layer_surface_v1_add_listener(g_layer_surface, &ls_listener, NULL);
    request_layer_configure();

    while (g_running && !g_configured) {
        if (wl_display_dispatch(g_display) < 0)
            return false;
    }
    return g_configured;
}

static void unmap_overlay_surface(void) {
    if (g_surface && g_overlay_mapped) {
        // Per wlr-layer-shell-unstable-v1, attaching NULL unmaps and returns the surface
        // to its unconfigured state until a bufferless commit + configure + ack completes.
        wl_surface_attach(g_surface, NULL, 0, 0);
        wl_surface_commit(g_surface);
        wl_display_flush(g_display);
        g_configured = false;
        g_configuring = false;
    }
    g_overlay_mapped = false;
    g_frame_pending = false;
    g_prev_dmg_valid = false;
    g_pending_dmg_valid = false;
    g_applied_dmg_valid = false;
    if (g_applied_alpha && g_on > 0)
        memset(g_applied_alpha, 0, (size_t)g_on);
    if (g_pending_alpha && g_on > 0)
        memset(g_pending_alpha, 0, (size_t)g_on);
    if (g_rendered_mat && g_gn > 0)
        memset(g_rendered_mat, 0, (size_t)g_gn * sizeof(float));
}

static void detach_overlay(void) {
    unmap_overlay_surface();
    if (g_display_mat && g_gn > 0)
        memset(g_display_mat, 0, (size_t)g_gn * sizeof(float));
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
    free(g_lw2); g_lw2 = NULL;
    free(g_applied_alpha); g_applied_alpha = NULL;
    free(g_pending_alpha); g_pending_alpha = NULL;
    free(g_ref_r); g_ref_r = NULL;
    free(g_ref_g); g_ref_g = NULL;
    free(g_ref_b); g_ref_b = NULL;
    free(g_ref_peak); g_ref_peak = NULL;
    free(g_cell_peak); g_cell_peak = NULL;
    free(g_changed); g_changed = NULL;
    free(g_chg_streak); g_chg_streak = NULL;
    free(g_age); g_age = NULL;
    free(g_raw_target); g_raw_target = NULL;
    free(g_despeckled); g_despeckled = NULL;
    free(g_blur_tmp); g_blur_tmp = NULL;
    free(g_mat_target); g_mat_target = NULL;
    free(g_display_mat); g_display_mat = NULL;
    free(g_rendered_mat); g_rendered_mat = NULL;
    g_ow = g_oh = g_on = 0;
    g_gw = g_gh = g_gn = 0;
    g_have_prev = false;
    g_lw2_updated = false;
    g_has_dimmed = false;
    g_prev_dmg_valid = false;
    g_pending_dmg_valid = false;
    g_applied_dmg_valid = false;
}

static bool ensure_grid(int w, int h) {
    int ow = (w + OV_PX - 1) / OV_PX;
    int oh = (h + OV_PX - 1) / OV_PX;
    int gw = (ow + 1) / 2;
    int gh = (oh + 1) / 2;
    if (ow == g_ow && oh == g_oh && gw == g_gw && gh == g_gh && g_age && g_lw2)
        return true;

    detach_overlay();
    free_grid();
    free_shm_buf(&g_ov_buf[0]);
    free_shm_buf(&g_ov_buf[1]);

    g_ow = ow;
    g_oh = oh;
    g_on = ow * oh;
    g_gw = gw;
    g_gh = gh;
    g_gn = gw * gh;

    g_lw2 = calloc((size_t)g_on, 1);
    g_applied_alpha = calloc((size_t)g_on, 1);
    g_pending_alpha = calloc((size_t)g_on, 1);

    g_ref_r = calloc((size_t)g_gn, 1);
    g_ref_g = calloc((size_t)g_gn, 1);
    g_ref_b = calloc((size_t)g_gn, 1);
    g_ref_peak = calloc((size_t)g_gn, 1);
    g_cell_peak = calloc((size_t)g_gn, 1);
    g_changed = calloc((size_t)g_gn, 1);
    g_chg_streak = calloc((size_t)g_gn, 1);

    g_age = calloc((size_t)g_gn, sizeof(float));
    g_raw_target = calloc((size_t)g_gn, sizeof(float));
    g_despeckled = calloc((size_t)g_gn, sizeof(float));
    g_blur_tmp = calloc((size_t)g_gn, sizeof(float));
    g_mat_target = calloc((size_t)g_gn, sizeof(float));
    g_display_mat = calloc((size_t)g_gn, sizeof(float));
    g_rendered_mat = calloc((size_t)g_gn, sizeof(float));

    for (int i = 0; i < MTW * MTH; i++) {
        g_tile_motion_age[i] = 999.0f;
        g_tile_motion_streak[i] = 0;
    }

    if (!g_lw2 || !g_applied_alpha || !g_pending_alpha ||
        !g_ref_r || !g_ref_g || !g_ref_b || !g_ref_peak || !g_cell_peak ||
        !g_changed || !g_chg_streak ||
        !g_age || !g_raw_target || !g_despeckled || !g_blur_tmp ||
        !g_mat_target || !g_display_mat || !g_rendered_mat) {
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

static inline float sample_applied_alpha_scaled(int px, int py, float sx, float sy) {
    if (!g_overlay_mapped || !g_applied_dmg_valid)
        return 0.0f;
    // Match GL bilinear filtering of the g_ow x g_oh overlay stretched over w x h
    float u = ((float)px + 0.5f) * sx - 0.5f;
    float v = ((float)py + 0.5f) * sy - 0.5f;
    if (u < (float)(g_applied_dmg_x0 - 1) || u > (float)(g_applied_dmg_x1 + 1) ||
        v < (float)(g_applied_dmg_y0 - 1) || v > (float)(g_applied_dmg_y1 + 1)) {
        return 0.0f;
    }
    int x0 = (int)floorf(u);
    int y0 = (int)floorf(v);
    float fx = u - (float)x0;
    float fy = v - (float)y0;
    int x1 = x0 + 1;
    int y1 = y0 + 1;
    if (x0 < 0) { x0 = 0; fx = 0.0f; }
    if (y0 < 0) { y0 = 0; fy = 0.0f; }
    if (x1 >= g_ow) x1 = g_ow - 1;
    if (y1 >= g_oh) y1 = g_oh - 1;
    if (x0 >= g_ow) x0 = g_ow - 1;
    if (y0 >= g_oh) y0 = g_oh - 1;
    uint8_t u00 = g_applied_alpha[y0 * g_ow + x0];
    uint8_t u10 = g_applied_alpha[y0 * g_ow + x1];
    uint8_t u01 = g_applied_alpha[y1 * g_ow + x0];
    uint8_t u11 = g_applied_alpha[y1 * g_ow + x1];
    if ((u00 | u10 | u01 | u11) == 0)
        return 0.0f;
    const float inv255 = 1.0f / 255.0f;
    float a00 = (float)u00 * inv255;
    float a10 = (float)u10 * inv255;
    float a01 = (float)u01 * inv255;
    float a11 = (float)u11 * inv255;
    float top = a00 + (a10 - a00) * fx;
    float bot = a01 + (a11 - a01) * fx;
    return clampf(top + (bot - top) * fy, 0.0f, MAX_ALPHA_CLAMP);
}

static inline float sample_applied_alpha(int px, int py, int w, int h) {
    if (!g_overlay_mapped || !g_applied_dmg_valid)
        return 0.0f;
    return sample_applied_alpha_scaled(px, py, (float)g_ow / (float)w, (float)g_oh / (float)h);
}

static inline float sample_unmasked_pixel(const uint32_t* px, int w, float sx, float sy, uint32_t fmt,
                                          int x, int y, float* rf_out, float* gf_out, float* bf_out, float* a_out) {
    uint8_t r, g, b;
    unpack_rgb(px[(size_t)y * (size_t)w + (size_t)x], fmt, &r, &g, &b);
    float a = sample_applied_alpha_scaled(x, y, sx, sy);
    *a_out = a;
    float rf, gf, bf;
    if (a > 0.0f) {
        float inv_a = 1.0f / (1.0f - a);
        rf = (float)r * inv_a;
        gf = (float)g * inv_a;
        bf = (float)b * inv_a;
        if (rf > 255.0f) rf = 255.0f;
        if (gf > 255.0f) gf = 255.0f;
        if (bf > 255.0f) bf = 255.0f;
    } else {
        rf = (float)r;
        gf = (float)g;
        bf = (float)b;
    }
    *rf_out = rf;
    *gf_out = gf;
    *bf_out = bf;
    return rf > gf ? (rf > bf ? rf : bf) : (gf > bf ? gf : bf);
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
    float sx_ov = (float)g_ow / (float)w;
    float sy_ov = (float)g_oh / (float)h;

    for (int gy = 0; gy < g_gh; gy++) {
        int ty = (gy * MTH) / g_gh;
        if (ty >= MTH) ty = MTH - 1;
        int oy_base = gy * 2;

        for (int gx = 0; gx < g_gw; gx++) {
            int tx = (gx * MTW) / g_gw;
            if (tx >= MTW) tx = MTW - 1;
            int idx = gy * g_gw + gx;
            int ox_base = gx * 2;

            float sr = 0.0f, sg = 0.0f, sb = 0.0f;
            float max_p2 = 0.0f;
            float cell_a = 0.0f;
            uint32_t cnt = 0;

            for (int sy = 0; sy < 2; sy++) {
                int oy = oy_base + sy;
                if (oy >= g_oh) continue;
                int y0 = oy * OV_PX;
                if (y0 >= h) y0 = h - 1;
                int y1 = y0 + 1;
                if (y1 >= h) y1 = h - 1;

                for (int sx = 0; sx < 2; sx++) {
                    int ox = ox_base + sx;
                    if (ox >= g_ow) continue;
                    int x0 = ox * OV_PX;
                    if (x0 >= w) x0 = w - 1;
                    int x1 = x0 + 1;
                    if (x1 >= w) x1 = w - 1;

                    float r0, g0, b0, a0;
                    float r1, g1, b1, a1;
                    float peak0 = sample_unmasked_pixel(px, w, sx_ov, sy_ov, fmt, x0, y0, &r0, &g0, &b0, &a0);
                    float peak1 = sample_unmasked_pixel(px, w, sx_ov, sy_ov, fmt, x1, y1, &r1, &g1, &b1, &a1);

                    float pmax = peak0 > peak1 ? peak0 : peak1;
                    float p2 = 0.25f * (peak0 + peak1) + 0.50f * pmax;
                    float lw = smoothstepf(PEAK_LOW, PEAK_HIGH, p2);
                    uint8_t new_lw = (uint8_t)(lw * 255.0f + 0.5f);
                    int oi = oy * g_ow + ox;
                    if (new_lw != g_lw2[oi]) {
                        g_lw2[oi] = new_lw;
                        if (g_display_mat[idx] >= 0.002f)
                            g_lw2_updated = true;
                    }

                    sr += r0 + r1;
                    sg += g0 + g1;
                    sb += b0 + b1;
                    cnt += 2;
                    if (p2 > max_p2) max_p2 = p2;
                    if (a0 > cell_a) cell_a = a0;
                    if (a1 > cell_a) cell_a = a1;
                }
            }
            if (cnt == 0)
                continue;

            int mr = (int)(sr / (float)cnt + 0.5f);
            int mg = (int)(sg / (float)cnt + 0.5f);
            int mb = (int)(sb / (float)cnt + 0.5f);
            int ml = (int)(max_p2 + 0.5f);
            if (mr > 255) mr = 255;
            if (mg > 255) mg = 255;
            if (mb > 255) mb = 255;
            if (ml > 255) ml = 255;

            bool chg = false;
            if (g_have_prev) {
                int dr = abs(mr - (int)g_ref_r[idx]);
                int dg = abs(mg - (int)g_ref_g[idx]);
                int db = abs(mb - (int)g_ref_b[idx]);
                int dmax = dr > dg ? dr : dg;
                if (db > dmax) dmax = db;
                int dl = abs(ml - (int)g_ref_peak[idx]);
                int tol_rgb = (cell_a > 0.08f) ? 18 : 13;
                int tol_l = (cell_a > 0.08f) ? 20 : 15;
                bool big_chg = (dmax > tol_rgb + 14 || dl > tol_l + 16);
                bool small_chg = (dmax > tol_rgb || dl > tol_l);

                if (big_chg) {
                    chg = true;
                    g_chg_streak[idx] = 0;
                } else if (small_chg) {
                    if (g_display_mat[idx] < 0.02f) {
                        chg = true;
                        g_chg_streak[idx] = 0;
                    } else if (++g_chg_streak[idx] >= 2) {
                        chg = true;
                        g_chg_streak[idx] = 0;
                    } else {
                        chg = false;
                    }
                } else {
                    chg = false;
                    g_chg_streak[idx] = 0;
                }
            }

            if (!g_have_prev || chg) {
                g_ref_r[idx] = (uint8_t)mr;
                g_ref_g[idx] = (uint8_t)mg;
                g_ref_b[idx] = (uint8_t)mb;
                g_ref_peak[idx] = (uint8_t)ml;
            } else {
                g_ref_r[idx] = (uint8_t)((3 * (int)g_ref_r[idx] + mr + 2) >> 2);
                g_ref_g[idx] = (uint8_t)((3 * (int)g_ref_g[idx] + mg + 2) >> 2);
                g_ref_b[idx] = (uint8_t)((3 * (int)g_ref_b[idx] + mb + 2) >> 2);
                g_ref_peak[idx] = (uint8_t)((3 * (int)g_ref_peak[idx] + ml + 2) >> 2);
            }
            g_changed[idx] = chg ? 1 : 0;
            g_cell_peak[idx] = (uint8_t)ml;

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

    // Sustained macro-tile motion detection with streak debounce
    bool tile_moving[MTW * MTH];
    int moving_tiles = 0;
    for (int i = 0; i < MTW * MTH; i++) {
        float frac = tile_total[i] > 0 ? (float)tile_changed[i] / (float)tile_total[i] : 0.0f;
        if (frac > 0.08f) {
            if (g_tile_motion_streak[i] < 255)
                g_tile_motion_streak[i]++;
            if (g_tile_motion_streak[i] >= 2 || g_tile_motion_age[i] <= MOTION_HOLD_SEC)
                g_tile_motion_age[i] = 0.0f;
        } else {
            g_tile_motion_age[i] += dt;
            if (g_tile_motion_age[i] > MOTION_HOLD_SEC)
                g_tile_motion_streak[i] = 0;
        }
        tile_moving[i] = (g_tile_motion_age[i] <= MOTION_HOLD_SEC);
        if (tile_moving[i])
            moving_tiles++;
    }
    g_any_moving = (moving_tiles > 0);
    bool large_video = (moving_tiles >= 4);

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

    // Calm 3-tier static aging
    float active_delay = clampf(g_delay, 10.0f, 300.0f);
    float max_strength = clampf(g_strength, 0.15f, MAX_ALPHA_CLAMP);
    float static_pad_age = active_delay * 0.4f;

    for (int gy = 0; gy < g_gh; gy++) {
        int ty = (gy * MTH) / g_gh;
        if (ty >= MTH) ty = MTH - 1;
        for (int gx = 0; gx < g_gw; gx++) {
            int tx = (gx * MTW) / g_gw;
            if (tx >= MTW) tx = MTW - 1;
            int idx = gy * g_gw + gx;
            float peak = (float)g_cell_peak[idx];

            if (g_changed[idx]) {
                g_age[idx] = 0.0f;
                g_raw_target[idx] = 0.0f;
                continue;
            }
            if (peak < PEAK_LOW) {
                g_age[idx] -= 2.0f * dt;
                if (g_age[idx] < 0.0f) g_age[idx] = 0.0f;
                g_raw_target[idx] = 0.0f;
                continue;
            }

            g_age[idx] += dt;
            float onset;
            float ramp;
            float cap;
            if (tile_ctx_moving[ty * MTW + tx]) {
                onset = active_delay;
                ramp = 25.0f;
                cap = max_strength;
            } else if (large_video) {
                onset = fmaxf(active_delay * 2.0f, 35.0f);
                ramp = 35.0f;
                cap = max_strength * 0.70f;
            } else {
                onset = fmaxf(active_delay * 4.0f, 120.0f);
                ramp = 60.0f;
                cap = max_strength * 0.45f;
            }

            if (g_age[idx] <= onset) {
                g_raw_target[idx] = 0.0f;
            } else {
                float progress = smoothstepf(0.0f, 1.0f, (g_age[idx] - onset) / ramp);
                g_raw_target[idx] = cap * progress;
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

    // Static-safe 1-cell dilation (reuse g_raw_target): never bleed into moving bright video
    for (int gy = 0; gy < g_gh; gy++) {
        for (int gx = 0; gx < g_gw; gx++) {
            int idx = gy * g_gw + gx;
            if (g_changed[idx] ||
                ((float)g_cell_peak[idx] >= PEAK_LOW && g_age[idx] < static_pad_age)) {
                g_raw_target[idx] = 0.0f;
                continue;
            }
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
            g_raw_target[idx] = m;
        }
    }
    box_blur_sep(g_raw_target, g_blur_tmp, g_mat_target, g_gw, g_gh, 1);

    // Peak preservation on static cells; accurately report bright dimmed pixels
    int dimmed_cells = 0;
    float clamp_cap = fminf(max_strength, MAX_ALPHA_CLAMP);
    for (int i = 0; i < g_gn; i++) {
        if (g_changed[i]) {
            g_mat_target[i] = 0.0f;
        } else {
            float t = fmaxf(g_despeckled[i], g_mat_target[i]);
            g_mat_target[i] = clampf(t, 0.0f, clamp_cap);
        }
        if (g_mat_target[i] >= UNMAP_EPS && (float)g_cell_peak[i] >= PEAK_LOW)
            dimmed_cells++;
    }
    g_has_dimmed = (dimmed_cells > 0);
    float pct = (float)dimmed_cells * 100.0f / (float)g_gn;
    if (g_verbose)
        fprintf(stderr, "[oled-care] sample %dx%d fmt=0x%x movTiles=%d dimmed=%d (%.1f%%)\n",
                w, h, fmt, moving_tiles, dimmed_cells, pct);
    emit_status(pct, g_any_moving, g_has_dimmed);
}

static inline float sample_display_mat(int gx, int gy, int sx, int sy) {
    // Cell (gx, gy) covers 2x2 overlay pixels; sub-pixel offset is +/-0.25 cell units
    int x0, x1, y0, y1;
    float fx, fy;
    if (sx == 0) {
        x0 = gx > 0 ? gx - 1 : 0;
        x1 = gx;
        fx = 0.75f;
    } else {
        x0 = gx;
        x1 = gx + 1 < g_gw ? gx + 1 : g_gw - 1;
        fx = 0.25f;
    }
    if (sy == 0) {
        y0 = gy > 0 ? gy - 1 : 0;
        y1 = gy;
        fy = 0.75f;
    } else {
        y0 = gy;
        y1 = gy + 1 < g_gh ? gy + 1 : g_gh - 1;
        fy = 0.25f;
    }
    float m00 = g_display_mat[y0 * g_gw + x0];
    float m10 = g_display_mat[y0 * g_gw + x1];
    float m01 = g_display_mat[y1 * g_gw + x0];
    float m11 = g_display_mat[y1 * g_gw + x1];
    float top = m00 + (m10 - m00) * fx;
    float bot = m01 + (m11 - m01) * fx;
    return top + (bot - top) * fy;
}

// --- Overlay fade & commit ---

static bool step_overlay(double now, bool* fast_anim) {
    *fast_anim = false;
    if (g_gn == 0 || g_on == 0)
        return false;

    if (g_frame_pending) {
        if (now - g_frame_pending_since < FRAME_PENDING_TIMEOUT_SEC) {
            *fast_anim = true;
            return true;
        }
        // Safety recovery if compositor dropped a frame callback
        commit_pending_to_applied();
        g_frame_pending = false;
    }

    float dt_step = (g_last_step_t > 0.0) ? clampf((float)(now - g_last_step_t), 0.01f, 0.25f) : 0.05f;
    g_last_step_t = now;

    bool use_hover = g_cursor_on_mon && g_cursor_settled;
    const float hover_outer_r2 = HOVER_OUTER_R * HOVER_OUTER_R;
    float max_a = 0.0f;
    bool animating = false;
    bool dirty = g_lw2_updated;

    for (int gy = 0; gy < g_gh; gy++) {
        float dy = use_hover ? ((float)gy - g_cursor_gy) : 1000.0f;
        bool row_near_cursor = use_hover && (fabsf(dy) < HOVER_OUTER_R);
        for (int gx = 0; gx < g_gw; gx++) {
            int idx = gy * g_gw + gx;
            float target = g_mat_target[idx];
            if (target > 0.0f && row_near_cursor) {
                float dx = (float)gx - g_cursor_gx;
                float d2 = dx * dx + dy * dy;
                if (d2 < hover_outer_r2) {
                    float dist = sqrtf(d2);
                    if (dist <= HOVER_INNER_R) {
                        target = 0.0f;
                    } else {
                        target *= (dist - HOVER_INNER_R) / (HOVER_OUTER_R - HOVER_INNER_R);
                    }
                }
            }
            float cur = g_display_mat[idx];
            float diff = target - cur;
            float next;
            if (fabsf(diff) <= 0.002f) {
                next = target;
            } else if (diff > 0.0f) {
                float step = DIM_RATE_PER_SEC * dt_step;
                if (step >= diff) {
                    next = target;
                } else {
                    next = cur + step;
                    animating = true;
                }
            } else {
                float rate = (g_mat_target[idx] < UNMAP_EPS) ? REVEAL_CHANGE_RATE : REVEAL_HOVER_RATE;
                float step = rate * dt_step;
                if (step >= -diff) {
                    next = target;
                } else {
                    next = cur - step;
                    animating = true;
                    *fast_anim = true;
                }
            }
            g_display_mat[idx] = next;
            if (next > max_a)
                max_a = next;
            if (fabsf(next - g_rendered_mat[idx]) >= 0.0035f)
                dirty = true;
        }
    }

    if (max_a < UNMAP_EPS) {
        if (g_overlay_mapped) {
            unmap_overlay_surface();
            if (g_verbose)
                fprintf(stderr, "[oled-care] overlay unmapped\n");
        }
        if (!animating && g_display_mat && g_gn > 0)
            memset(g_display_mat, 0, (size_t)g_gn * sizeof(float));
        g_lw2_updated = false;
        return animating;
    }

    if (!dirty && g_overlay_mapped)
        return animating;

    if (!g_configured) {
        if (!g_configuring)
            request_layer_configure();
        *fast_anim = true;
        return true;
    }

    struct shm_buf* buf = !g_ov_buf[0].busy ? &g_ov_buf[0] : (!g_ov_buf[1].busy ? &g_ov_buf[1] : NULL);
    if (!buf) {
        *fast_anim = true;
        return true;
    }
    if (!ensure_shm_buf(buf, g_ow, g_oh, WL_SHM_FORMAT_ARGB8888, true))
        return false;

    if (buf->prev_dmg_valid) {
        int cy0 = buf->prev_dmg_y0 < 0 ? 0 : buf->prev_dmg_y0;
        int cy1 = buf->prev_dmg_y1 >= buf->h ? buf->h - 1 : buf->prev_dmg_y1;
        if (cy1 >= cy0)
            memset(buf->px + (size_t)cy0 * (size_t)buf->w, 0, (size_t)(cy1 - cy0 + 1) * (size_t)buf->w * 4u);
    }
    if (g_pending_dmg_valid) {
        int cy0 = g_pending_dmg_y0 < 0 ? 0 : g_pending_dmg_y0;
        int cy1 = g_pending_dmg_y1 >= g_oh ? g_oh - 1 : g_pending_dmg_y1;
        if (cy1 >= cy0)
            memset(g_pending_alpha + (size_t)cy0 * (size_t)g_ow, 0, (size_t)(cy1 - cy0 + 1) * (size_t)g_ow);
    }

    bool cur_valid = false;
    int cur_x0 = g_ow, cur_y0 = g_oh, cur_x1 = -1, cur_y1 = -1;
    const float inv255 = 1.0f / 255.0f;

    for (int gy = 0; gy < g_gh; gy++) {
        int oy_base = gy * 2;
        for (int gx = 0; gx < g_gw; gx++) {
            int idx = gy * g_gw + gx;
            if (g_display_mat[idx] < 0.002f)
                continue;
            int ox_base = gx * 2;
            for (int sy = 0; sy < 2; sy++) {
                int oy = oy_base + sy;
                if (oy >= g_oh) continue;
                int row_off = oy * g_ow;
                for (int sx = 0; sx < 2; sx++) {
                    int ox = ox_base + sx;
                    if (ox >= g_ow) continue;
                    uint8_t lw = g_lw2[row_off + ox];
                    if (lw == 0)
                        continue;
                    float mat = sample_display_mat(gx, gy, sx, sy);
                    float a = clampf(mat * ((float)lw * inv255), 0.0f, MAX_ALPHA_CLAMP);
                    uint32_t au = (uint32_t)(a * 255.0f + 0.5f);
                    if (au == 0)
                        continue;
                    // Premultiplied black: RGB = 0, A = au
                    buf->px[row_off + ox] = au << 24;
                    g_pending_alpha[row_off + ox] = (uint8_t)au;
                    if (!cur_valid) {
                        cur_valid = true;
                        cur_x0 = cur_x1 = ox;
                        cur_y0 = cur_y1 = oy;
                    } else {
                        if (ox < cur_x0) cur_x0 = ox;
                        if (ox > cur_x1) cur_x1 = ox;
                        if (oy < cur_y0) cur_y0 = oy;
                        if (oy > cur_y1) cur_y1 = oy;
                    }
                }
            }
        }
    }

    if (!cur_valid) {
        buf->prev_dmg_valid = false;
        g_pending_dmg_valid = false;
        if (g_overlay_mapped) {
            unmap_overlay_surface();
            if (g_verbose)
                fprintf(stderr, "[oled-care] overlay detached (luminance gate empty)\n");
        }
        memcpy(g_rendered_mat, g_display_mat, (size_t)g_gn * sizeof(float));
        g_lw2_updated = false;
        return animating;
    }

    int ux0 = cur_x0, uy0 = cur_y0, ux1 = cur_x1, uy1 = cur_y1;
    if (g_prev_dmg_valid) {
        if (g_prev_dmg_x0 < ux0) ux0 = g_prev_dmg_x0;
        if (g_prev_dmg_y0 < uy0) uy0 = g_prev_dmg_y0;
        if (g_prev_dmg_x1 > ux1) ux1 = g_prev_dmg_x1;
        if (g_prev_dmg_y1 > uy1) uy1 = g_prev_dmg_y1;
    }
    buf->prev_dmg_valid = true;
    buf->prev_dmg_x0 = cur_x0;
    buf->prev_dmg_y0 = cur_y0;
    buf->prev_dmg_x1 = cur_x1;
    buf->prev_dmg_y1 = cur_y1;
    g_pending_dmg_valid = true;
    g_pending_dmg_x0 = cur_x0;
    g_pending_dmg_y0 = cur_y0;
    g_pending_dmg_x1 = cur_x1;
    g_pending_dmg_y1 = cur_y1;
    g_prev_dmg_valid = true;
    g_prev_dmg_x0 = cur_x0;
    g_prev_dmg_y0 = cur_y0;
    g_prev_dmg_x1 = cur_x1;
    g_prev_dmg_y1 = cur_y1;

    buf->busy = true;
    g_frame_pending = true;
    g_frame_pending_since = now;
    struct wl_callback* cb = wl_surface_frame(g_surface);
    wl_callback_add_listener(cb, &frame_listener, NULL);
    wl_surface_attach(g_surface, buf->wl, 0, 0);
    wl_surface_damage_buffer(g_surface, ux0, uy0, ux1 - ux0 + 1, uy1 - uy0 + 1);
    wl_surface_commit(g_surface);
    wl_display_flush(g_display);
    g_overlay_mapped = true;

    memcpy(g_rendered_mat, g_display_mat, (size_t)g_gn * sizeof(float));
    g_lw2_updated = false;
    return animating;
}

// --- Socket2 event handling ---

static void clear_static_state(double now, double* next_sample, bool* animating, bool* fast_anim, double* next_fade) {
    if (g_gn > 0) {
        memset(g_mat_target, 0, (size_t)g_gn * sizeof(float));
        memset(g_age, 0, (size_t)g_gn * sizeof(float));
        memset(g_chg_streak, 0, (size_t)g_gn);
    }
    for (int i = 0; i < MTW * MTH; i++) {
        g_tile_motion_age[i] = 999.0f;
        g_tile_motion_streak[i] = 0;
    }
    g_have_prev = false;
    g_has_dimmed = false;
    g_any_moving = false;
    emit_status(0.0f, false, false);
    if (g_overlay_mapped) {
        *animating = step_overlay(now, fast_anim);
        if (*animating)
            *next_fade = now + (*fast_anim ? FAST_FADE_MS : SLOW_FADE_MS) * 0.001;
        else
            *next_fade = 0.0;
    }
    *next_sample = now + 0.6;
}

static void handle_socket2_line(const char* line, double now, double* next_sample,
                                bool* animating, bool* fast_anim, double* next_fade) {
    if (!strncmp(line, "workspace>>", 11) ||
        !strncmp(line, "workspacev2>>", 13) ||
        !strncmp(line, "focusedmon>>", 12) ||
        !strncmp(line, "activespecial>>", 15) ||
        !strncmp(line, "fullscreen>>", 12)) {
        if (g_verbose)
            fprintf(stderr, "[oled-care] s2 reset: %s\n", line);
        clear_static_state(now, next_sample, animating, fast_anim, next_fade);
    } else if (!strncmp(line, "activewindow>>", 14) ||
               !strncmp(line, "openwindow>>", 12) ||
               !strncmp(line, "closewindow>>", 13) ||
               !strncmp(line, "movewindow>>", 12) ||
               !strncmp(line, "changefloatingmode>>", 20)) {
        double target = now + 0.30;
        if (target < *next_sample)
            *next_sample = target;
    } else if (!strncmp(line, "monitoradded>>", 14) ||
               !strncmp(line, "monitorremoved>>", 16)) {
        refresh_monitor_pos();
    }
}

static void handle_socket2(double now, double* next_sample, bool* animating, bool* fast_anim, double* next_fade) {
    if (g_s2_fd < 0)
        return;
    char tmp[512];
    for (;;) {
        ssize_t n = read(g_s2_fd, tmp, sizeof tmp);
        if (n == 0) {
            close(g_s2_fd);
            g_s2_fd = -1;
            g_s2_len = 0;
            return;
        }
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                return;
            close(g_s2_fd);
            g_s2_fd = -1;
            g_s2_len = 0;
            return;
        }
        for (ssize_t i = 0; i < n; i++) {
            char c = tmp[i];
            if (c == '\n') {
                g_s2_buf[g_s2_len] = '\0';
                if (g_s2_len > 0)
                    handle_socket2_line(g_s2_buf, now, next_sample, animating, fast_anim, next_fade);
                g_s2_len = 0;
            } else if (g_s2_len + 1 < sizeof g_s2_buf) {
                g_s2_buf[g_s2_len++] = c;
            }
        }
    }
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

static bool handle_stdin(bool* stdin_open) {
    char tmp[256];
    ssize_t n = read(STDIN_FILENO, tmp, sizeof tmp);
    if (n == 0) {
        *stdin_open = false;
        g_running = 0;
        return false;
    }
    if (n < 0) {
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
            *stdin_open = false;
            g_running = 0;
        }
        return false;
    }
    bool updated = false;
    for (ssize_t i = 0; i < n; i++) {
        char c = tmp[i];
        if (c == '\n') {
            g_stdin_buf[g_stdin_len] = '\0';
            if (g_stdin_len > 0) {
                parse_json_float(g_stdin_buf, "strength", &g_strength, 0.15f, MAX_ALPHA_CLAMP);
                parse_json_float(g_stdin_buf, "delay", &g_delay, 10.0f, 300.0f);
                parse_json_float(g_stdin_buf, "interval", &g_interval, 2.0f, 15.0f);
                updated = true;
                if (g_verbose)
                    fprintf(stderr, "[oled-care] updated config: strength=%.2f delay=%.0f interval=%.1f\n",
                            g_strength, g_delay, g_interval);
            }
            g_stdin_len = 0;
        } else if (g_stdin_len + 1 < sizeof g_stdin_buf) {
            g_stdin_buf[g_stdin_len++] = c;
        }
    }
    return updated;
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

    g_s2_fd = hypr_open_socket2();
    if (g_verbose)
        fprintf(stderr, "[oled-care] socket2 fd=%d\n", g_s2_fd);

    double start_t = now_sec();
    double next_sample = start_t + 0.5;
    double last_sample = 0.0;
    double next_cursor = 0.0;
    double next_fade = 0.0;
    bool animating = false;
    bool fast_anim = false;
    g_last_step_t = start_t;

    while (g_running) {
        double t = now_sec();

        if (t >= next_sample) {
            if (g_frame_pending && (t - g_frame_pending_since) < 0.25) {
                // Wait briefly for in-flight commit to land so alpha inversion matches framebuffer
                next_sample = t + 0.02;
            } else {
                float dt;
                if (last_sample > 0.0 && (t - last_sample) > (double)g_interval * 3.0) {
                    // Suspend / long stall discontinuity: reset history so wake never insta-dims
                    g_have_prev = false;
                    dt = g_interval;
                } else {
                    dt = last_sample > 0.0 ? (float)(t - last_sample) : g_interval;
                }
                if (dt < 0.5f) dt = 0.5f;
                if (dt > 30.0f) dt = 30.0f;

                if (capture_one_frame()) {
                    last_sample = t;
                    analyze_frame(dt);
                    if (g_has_dimmed || g_overlay_mapped) {
                        poll_cursor_pos(now_sec());
                        animating = step_overlay(now_sec(), &fast_anim);
                        double nt = now_sec();
                        int c_ms = (nt - g_cursor_last_move_t < CURSOR_IDLE_AFTER_SEC) ? CURSOR_ACTIVE_MS : CURSOR_IDLE_MS;
                        next_cursor = nt + c_ms * 0.001;
                        next_fade = animating ? nt + (fast_anim ? FAST_FADE_MS : SLOW_FADE_MS) * 0.001 : 0.0;
                    }
                }
                next_sample = now_sec() + g_interval;
                t = now_sec();
            }
        }

        if ((g_has_dimmed || g_overlay_mapped) && t >= next_cursor) {
            if (poll_cursor_pos(t)) {
                animating = step_overlay(t, &fast_anim);
                if (animating)
                    next_fade = t + (fast_anim ? FAST_FADE_MS : SLOW_FADE_MS) * 0.001;
            }
            int c_ms = (t - g_cursor_last_move_t < CURSOR_IDLE_AFTER_SEC) ? CURSOR_ACTIVE_MS : CURSOR_IDLE_MS;
            next_cursor = t + c_ms * 0.001;
        }

        if (animating && next_fade > 0.0 && t >= next_fade) {
            animating = step_overlay(t, &fast_anim);
            next_fade = animating ? t + (fast_anim ? FAST_FADE_MS : SLOW_FADE_MS) * 0.001 : 0.0;
        }

        double wake = next_sample;
        if ((g_has_dimmed || g_overlay_mapped) && next_cursor > 0.0 && next_cursor < wake)
            wake = next_cursor;
        if (animating && next_fade > 0.0 && next_fade < wake)
            wake = next_fade;
        int wait_ms = (int)((wake - now_sec()) * 1000.0);
        if (wait_ms < 5) wait_ms = 5;
        if (wait_ms > 5000) wait_ms = 5000;

        wl_display_flush(g_display);
        struct pollfd fds[3];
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
        int s2_idx = -1;
        if (g_s2_fd >= 0) {
            s2_idx = nfds;
            fds[nfds].fd = g_s2_fd;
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
            if (handle_stdin(&watch_stdin)) {
                double soon = now_sec() + 0.15;
                if (soon < next_sample)
                    next_sample = soon;
            }
        }
        if (s2_idx >= 0 && (fds[s2_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            handle_socket2(now_sec(), &next_sample, &animating, &fast_anim, &next_fade);
        }
        if (fds[0].revents & POLLIN) {
            if (wl_display_dispatch(g_display) < 0) {
                int werr = wl_display_get_error(g_display);
                if (werr == EPROTO) {
                    const struct wl_interface* iface = NULL;
                    uint32_t id = 0;
                    uint32_t code = wl_display_get_protocol_error(g_display, &iface, &id);
                    fprintf(stderr, "[oled-care] wayland protocol error %u on %s#%u\n",
                            code, iface ? iface->name : "?", id);
                } else {
                    fprintf(stderr, "[oled-care] wayland display error: %s (%d)\n", strerror(werr), werr);
                }
                break;
            }
            if (animating && g_configured && !g_overlay_mapped)
                next_fade = now_sec();
        } else if (fds[0].revents & (POLLHUP | POLLERR)) {
            fprintf(stderr, "[oled-care] wayland socket closed (revents=0x%x)\n", fds[0].revents);
            break;
        }
    }

    // Clean teardown: detach buffer and destroy overlay
    detach_overlay();
    if (g_s2_fd >= 0) {
        close(g_s2_fd);
        g_s2_fd = -1;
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
