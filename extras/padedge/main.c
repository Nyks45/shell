// caelestia-padedge: one finger sliding up or down along the touchpad's left or right edge, for
// volume and brightness (services/PadEdges.qml). It only listens beside libinput, which itself keeps
// the pointer still for a touch in that strip (it takes it for a resting palm). The kernel is asked
// for nothing but finger positions, so it sleeps through clicks and everything else.
//
// stdout, one a line:  "left <mm>" / "right <mm>" (up is positive, since the last line), "end"
// --replay FILE WIDTH HEIGHT UNITS_PER_MM: recorded events instead of the touchpad (tests)
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <math.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define SLOTS 10
static const double EDGE  = 7;    // mm: a slide starts this close to the side ...
static const double STAY  = 14;   // ... and stays this close
static const double START = 4;    // mm up or down before it counts
static const double SWIFT = 0.6;  // s: a finger that rested there longer first is a palm

struct finger {
    bool   down;
    double x, y; // mm
};

static struct finger fingers[SLOTS];
static int           slot;
static double        width, unitsX = 1, unitsY = 1;

// The slide: none, a finger that may become one, one, or not until every finger is up
static enum { NONE, MAYBE, SLIDE, SPENT } state;
static int    which, side; // side: 0 left, 1 right
static double startX, startY, lastY, startT;

static void frame(double t) {
    int down = 0, first = -1;
    for (int i = 0; i < SLOTS; i++)
        if (fingers[i].down) {
            down++;
            first = i;
        }
    if (state == SLIDE && (down != 1 || !fingers[which].down)) {
        puts("end");
        fflush(stdout);
        state = SPENT;
    }
    if (down == 0) {
        state = NONE;
        return;
    }
    if (down > 1) {
        state = SPENT;
        return;
    }
    const struct finger* f = &fingers[first];
    const double         in = fmin(f->x, width - f->x);
    if (state == NONE) {
        which  = first;
        side   = f->x > width / 2;
        startX = f->x;
        startY = lastY = f->y;
        startT = t;
        state  = in <= EDGE ? MAYBE : SPENT;
        return;
    }
    if (state == SPENT || first != which)
        return;
    if (in > STAY) {
        if (state == SLIDE) {
            puts("end");
            fflush(stdout);
        }
        state = SPENT;
        return;
    }
    if (state == MAYBE) {
        const double dx = fabs(f->x - startX), dy = fabs(f->y - startY);
        if (dy < 1 && t - startT > SWIFT)
            state = SPENT;
        else if (dx > 4 && dx > dy)
            state = SPENT;
        else if (dy >= START && dy > 2 * dx) {
            state = SLIDE;
            lastY = f->y;
        }
        return;
    }
    const double d = lastY - f->y;
    if (fabs(d) >= 0.4) {
        lastY = f->y;
        printf("%s %.2f\n", side ? "right" : "left", d);
        fflush(stdout);
    }
}

static void event(const struct input_event* e) {
    if (e->type == EV_ABS) {
        if (e->code == ABS_MT_SLOT)
            slot = e->value >= 0 && e->value < SLOTS ? e->value : 0;
        else if (e->code == ABS_MT_TRACKING_ID)
            fingers[slot].down = e->value >= 0;
        else if (e->code == ABS_MT_POSITION_X)
            fingers[slot].x = e->value / unitsX;
        else if (e->code == ABS_MT_POSITION_Y)
            fingers[slot].y = e->value / unitsY;
    } else if (e->type == EV_SYN && e->code == SYN_REPORT)
        frame(e->input_event_sec + e->input_event_usec / 1e6);
    else if (e->type == EV_SYN && e->code == SYN_DROPPED) {
        memset(fingers, 0, sizeof(fingers));
        state = SPENT;
    }
}

static bool has(const unsigned char* bits, int n) {
    return bits[n / 8] >> (n % 8) & 1;
}

static int openTouchpad(void) {
    DIR* d = opendir("/dev/input");
    if (!d)
        return -1;
    int found = -1;
    for (struct dirent* e; found < 0 && (e = readdir(d));) {
        if (strncmp(e->d_name, "event", 5))
            continue;
        const int     fd = openat(dirfd(d), e->d_name, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        unsigned char props[INPUT_PROP_CNT / 8 + 1] = {0}, abs[ABS_CNT / 8 + 1] = {0};
        if (fd < 0)
            continue;
        struct input_absinfo x, y;
        if (ioctl(fd, EVIOCGPROP(sizeof(props)), props) >= 0 && has(props, INPUT_PROP_POINTER) && !has(props, INPUT_PROP_DIRECT) && ioctl(fd, EVIOCGBIT(EV_ABS, sizeof(abs)), abs) >= 0 &&
            has(abs, ABS_MT_POSITION_X) && ioctl(fd, EVIOCGABS(ABS_MT_POSITION_X), &x) >= 0 && ioctl(fd, EVIOCGABS(ABS_MT_POSITION_Y), &y) >= 0 && x.resolution > 0 && y.resolution > 0) {
            unitsX = x.resolution;
            unitsY = y.resolution;
            width  = (x.maximum - x.minimum) / unitsX;
            // (libinput leaves small touchpads' edges alone: the pointer would move there)
            if (width >= 70)
                found = fd;
        }
        if (found < 0)
            close(fd);
    }
    closedir(d);
    if (found >= 0) {
        // Only what's used: no wakeups for the rest
        unsigned char abs[ABS_CNT / 8 + 1] = {0}, none[KEY_CNT / 8 + 1] = {0};
        for (const int* c = (const int[]){ABS_MT_SLOT, ABS_MT_TRACKING_ID, ABS_MT_POSITION_X, ABS_MT_POSITION_Y, -1}; *c >= 0; c++)
            abs[*c / 8] |= 1 << (*c % 8);
        struct input_mask m = {EV_ABS, sizeof(abs), (uintptr_t)abs};
        ioctl(found, EVIOCSMASK, &m);
        m = (struct input_mask){EV_KEY, sizeof(none), (uintptr_t)none};
        ioctl(found, EVIOCSMASK, &m);
        m = (struct input_mask){EV_MSC, 1, (uintptr_t)none};
        ioctl(found, EVIOCSMASK, &m);
        memset(fingers, 0, sizeof(fingers));
        slot  = 0;
        state = NONE;
    }
    return found;
}

int main(int argc, char** argv) {
    struct input_event e[64];
    if (argc == 6 && !strcmp(argv[1], "--replay")) {
        FILE* f = fopen(argv[2], "rb");
        unitsX = unitsY = atof(argv[5]);
        width           = atof(argv[3]) / unitsX;
        while (f && fread(e, sizeof(*e), 1, f) == 1)
            event(e);
        return 0;
    }
    while (true) {
        const int fd = openTouchpad();
        if (fd < 0) {
            // None now (after resume it may take a moment); the shell going away still ends this
            struct pollfd p = {0, POLLIN, 0};
            if (poll(&p, 1, 5000) > 0 && read(0, e, sizeof(e)) <= 0)
                return 0;
            continue;
        }
        while (true) {
            struct pollfd p[2] = {{fd, POLLIN, 0}, {0, POLLIN, 0}};
            if (poll(p, 2, -1) < 0 && errno != EINTR)
                return 1;
            if (p[1].revents && read(0, e, sizeof(e)) <= 0)
                return 0;
            if (p[0].revents) {
                const ssize_t n = read(fd, e, sizeof(e));
                if (n < 0 && errno != EAGAIN && errno != EINTR)
                    break;
                for (ssize_t i = 0; i < n / (ssize_t)sizeof(*e); i++)
                    event(&e[i]);
            }
        }
        close(fd);
        if (state == SLIDE) {
            puts("end");
            fflush(stdout);
        }
    }
}
