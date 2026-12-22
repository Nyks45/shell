// caelestia-tone: the picture's light and tint, set in the display hardware (Hyprland's CTM
// protocol), so it costs no GPU time and stays out of screenshots. services/ScreenTone.qml says
// what to show; this does the fading, one small step at a time and only as often as a step can be
// seen (a half-hour fade wakes it every few seconds).
//
// stdin, one command a line:
//   fade <ms> <output> <9 matrix values, row by row>   go there from what it shows now
//   light <backlight device> <raw>                     the backlight to leave behind when it ends
//   light -                                            nothing to leave behind
// It ends with its stdin (the shell went away): first the backlight, then the picture is as before.
#define _GNU_SOURCE
#include "hyprland-ctm-control-v1-client-protocol.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>

#define MAX_OUTPUTS 16

struct output {
    struct wl_output* wl;
    uint32_t          id;
    char              name[64];
};

// By output name, kept when it's unplugged: plugged in again it gets its look back
struct tone {
    char   name[64];
    float  from[9], to[9], now[9];
    double start, length; // ms
    bool   moving;
};

static struct output                          outputs[MAX_OUTPUTS];
static struct tone                            tones[MAX_OUTPUTS];
static int                                    toneCount;
static struct wl_display*                     display;
static struct wl_registry*                    registry;
static struct hyprland_ctm_control_manager_v1* manager;
static uint32_t                               managerId, managerVersion;
static bool                                   blocked, dirty;
static char                                   lightDevice[128];
static long                                   lightRaw = -1;
static volatile sig_atomic_t                  ending;

static double nowMs(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void onSignal(int s) {
    (void)s;
    ending = 1;
}

static void onBlocked(void* d, struct hyprland_ctm_control_manager_v1* m) {
    (void)d;
    (void)m;
    blocked = true;
}
static const struct hyprland_ctm_control_manager_v1_listener managerListener = {.blocked = onBlocked};

static void bindManager(void) {
    if (!managerId || managerVersion < 2)
        return;
    blocked = false;
    manager = wl_registry_bind(registry, managerId, &hyprland_ctm_control_manager_v1_interface, 2);
    hyprland_ctm_control_manager_v1_add_listener(manager, &managerListener, NULL);
    dirty = true;
}

static void onName(void* d, struct wl_output* o, const char* name) {
    (void)o;
    snprintf(((struct output*)d)->name, sizeof(((struct output*)d)->name), "%s", name);
    dirty = true;
}
static void onGeometry(void* d, struct wl_output* o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t s, const char* a, const char* b, int32_t t) {
    (void)d, (void)o, (void)x, (void)y, (void)w, (void)h, (void)s, (void)a, (void)b, (void)t;
}
static void onMode(void* d, struct wl_output* o, uint32_t f, int32_t w, int32_t h, int32_t r) {
    (void)d, (void)o, (void)f, (void)w, (void)h, (void)r;
}
static void onDone(void* d, struct wl_output* o) {
    (void)d, (void)o;
}
static void onScale(void* d, struct wl_output* o, int32_t s) {
    (void)d, (void)o, (void)s;
}
static void onDescription(void* d, struct wl_output* o, const char* s) {
    (void)d, (void)o, (void)s;
}
static const struct wl_output_listener outputListener = {onGeometry, onMode, onDone, onScale, onName, onDescription};

static void onGlobal(void* d, struct wl_registry* r, uint32_t id, const char* iface, uint32_t version) {
    (void)d;
    if (!strcmp(iface, wl_output_interface.name) && version >= 4) {
        for (int i = 0; i < MAX_OUTPUTS; i++)
            if (!outputs[i].wl) {
                outputs[i].id = id;
                outputs[i].wl = wl_registry_bind(r, id, &wl_output_interface, 4);
                wl_output_add_listener(outputs[i].wl, &outputListener, &outputs[i]);
                break;
            }
    } else if (!strcmp(iface, hyprland_ctm_control_manager_v1_interface.name)) {
        managerId      = id;
        managerVersion = version;
    }
}
static void onGlobalRemove(void* d, struct wl_registry* r, uint32_t id) {
    (void)d, (void)r;
    for (int i = 0; i < MAX_OUTPUTS; i++)
        if (outputs[i].wl && outputs[i].id == id) {
            wl_output_release(outputs[i].wl);
            memset(&outputs[i], 0, sizeof(outputs[i]));
        }
}
static const struct wl_registry_listener registryListener = {onGlobal, onGlobalRemove};

static struct tone* toneFor(const char* name) {
    for (int i = 0; i < toneCount; i++)
        if (!strcmp(tones[i].name, name))
            return &tones[i];
    if (toneCount == MAX_OUTPUTS)
        return NULL;
    struct tone* t = &tones[toneCount++];
    memset(t, 0, sizeof(*t));
    snprintf(t->name, sizeof(t->name), "%s", name);
    t->now[0] = t->now[4] = t->now[8] = 1;
    memcpy(t->to, t->now, sizeof(t->to));
    return t;
}

static void command(char* line) {
    char   name[128];
    double ms;
    float  m[9];
    long   raw;
    if (sscanf(line, "fade %lf %63s %f %f %f %f %f %f %f %f %f", &ms, name, m, m + 1, m + 2, m + 3, m + 4, m + 5, m + 6, m + 7, m + 8) == 11) {
        for (int i = 0; i < 9; i++)
            if (!isfinite(m[i]) || m[i] < 0 || m[i] > 4)
                return;
        struct tone* t = toneFor(name);
        if (!t)
            return;
        memcpy(t->from, t->now, sizeof(t->from));
        memcpy(t->to, m, sizeof(t->to));
        t->start  = nowMs();
        t->length = isfinite(ms) && ms > 0 ? ms : 0;
        t->moving = true;
    } else if (sscanf(line, "light %127s %ld", name, &raw) == 2 && raw >= 0 && !strchr(name, '/')) {
        strcpy(lightDevice, name);
        lightRaw = raw;
    } else if (!strncmp(line, "light -", 7))
        lightRaw = -1;
}

// Moves the fades on; returns ms until the next step worth showing, -1 with nothing moving
static double step(void) {
    const double now  = nowMs();
    double       wait = -1;
    for (int i = 0; i < toneCount; i++) {
        struct tone* t = &tones[i];
        if (!t->moving)
            continue;
        const double p = t->length > 0 ? fmin(1, (now - t->start) / t->length) : 1;
        float        most = 0;
        for (int k = 0; k < 9; k++) {
            t->now[k] = t->from[k] + (t->to[k] - t->from[k]) * p;
            most      = fmaxf(most, fabsf(t->to[k] - t->from[k]));
        }
        dirty = true;
        if (p >= 1) {
            t->moving = false;
            continue;
        }
        // (the protocol carries 1/256ths)
        const double next = fmin(fmax(t->length / fmax(1, 256 * most), 8), t->length - (now - t->start) + 0.5);
        wait              = wait < 0 ? next : fmin(wait, next);
    }
    return wait;
}

static void show(void) {
    if (!manager || blocked || !dirty)
        return;
    dirty = false;
    for (int i = 0; i < MAX_OUTPUTS; i++)
        for (int k = 0; outputs[i].wl && k < toneCount; k++)
            if (!strcmp(outputs[i].name, tones[k].name)) {
                wl_fixed_t f[9];
                for (int e = 0; e < 9; e++)
                    f[e] = wl_fixed_from_double(tones[k].now[e]);
                hyprland_ctm_control_manager_v1_set_ctm_for_output(manager, outputs[i].wl, f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8]);
            }
    hyprland_ctm_control_manager_v1_commit(manager);
}

static void leaveLight(void) {
    if (lightRaw < 0)
        return;
    char device[160], raw[32];
    snprintf(device, sizeof(device), "--device=%s", lightDevice);
    snprintf(raw, sizeof(raw), "%ld", lightRaw);
    const pid_t child = fork();
    if (child == 0) {
        const int null = open("/dev/null", O_RDWR);
        dup2(null, 0);
        dup2(null, 1);
        dup2(null, 2);
        execlp("brightnessctl", "brightnessctl", "--class=backlight", device, "set", raw, NULL);
        _exit(127);
    }
    if (child > 0)
        waitpid(child, NULL, 0);
}

int main(void) {
    struct sigaction sa = {.sa_handler = onSignal};
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    display = wl_display_connect(NULL);
    if (!display)
        return 1;
    registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &registryListener, NULL);
    wl_display_roundtrip(display);
    if (!managerId || managerVersion < 2) {
        fprintf(stderr, "no CTM control here\n");
        return 2;
    }
    bindManager();
    wl_display_roundtrip(display);

    char   buf[8192];
    size_t have    = 0;
    double retryAt = 0;
    while (!ending) {
        double wait = step();
        // Another program holds it (hyprsunset): it's ours once that ends
        if (blocked && manager) {
            hyprland_ctm_control_manager_v1_destroy(manager);
            manager = NULL;
            retryAt = nowMs() + 1000;
        }
        if (!manager) {
            if (nowMs() >= retryAt)
                bindManager();
            wait = wait < 0 ? 1000 : fmin(wait, 1000);
        }
        show();
        while (wl_display_prepare_read(display) != 0)
            wl_display_dispatch_pending(display);
        if (wl_display_flush(display) < 0 && errno != EAGAIN) {
            wl_display_cancel_read(display);
            break;
        }
        struct pollfd p[2] = {{wl_display_get_fd(display), POLLIN, 0}, {0, POLLIN, 0}};
        const int     n    = poll(p, 2, wait < 0 ? -1 : (int)ceil(wait));
        if (n > 0 && p[0].revents)
            wl_display_read_events(display);
        else
            wl_display_cancel_read(display);
        if (wl_display_dispatch_pending(display) < 0)
            break;
        if (n > 0 && p[1].revents) {
            const ssize_t r = read(0, buf + have, sizeof(buf) - 1 - have);
            if (r == 0 || (r < 0 && errno != EINTR && errno != EAGAIN))
                break;
            if (r > 0)
                have += r;
            buf[have]  = 0;
            char* line = buf;
            for (char* end; (end = strchr(line, '\n')); line = end + 1) {
                *end = 0;
                command(line);
            }
            have = strlen(line);
            memmove(buf, line, have);
            if (have == sizeof(buf) - 1)
                have = 0;
        }
    }
    leaveLight();
    if (manager)
        hyprland_ctm_control_manager_v1_destroy(manager);
    wl_display_flush(display);
    wl_display_disconnect(display);
    return 0;
}
