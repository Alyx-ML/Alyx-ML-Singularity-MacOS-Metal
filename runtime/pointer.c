/* The mouse pointer of the game: see pointer.h. */
#include "pointer.h"
#include <math.h>
#include <pthread.h>

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static struct {
    int active, blank, hidden, clip, exclusive;
    int l, t, r, b;           /* the clip rectangle: l <= x < r, t <= y < b */
    int held;
    double x, y;              /* the game's pointer position while the Mac pointer is held */
    double jump_x, jump_y;    /* the jumps that the next movement contains (points) */
} P;

#define LOCKED(statement) do { pthread_mutex_lock(&mu); statement; pthread_mutex_unlock(&mu); } while (0)

static double limit(double v, int lo, int hi) { return v < lo ? lo : v > hi - 1 ? hi - 1 : v; }
static void place(double x, double y) {   /* mu held */
    P.x = P.clip ? limit(x, P.l, P.r) : x;
    P.y = P.clip ? limit(y, P.t, P.b) : y;
}

void pointer_set_active(int active) { LOCKED(P.active = active != 0); }
void pointer_set_image(int blank) { LOCKED(P.blank = blank != 0); }
void pointer_set_shown(int shown) { LOCKED(P.hidden = !shown); }
void pointer_set_exclusive(int on) { LOCKED(P.exclusive = on != 0); }
void pointer_set_clip(int on, int l, int t, int r, int b) {
    pthread_mutex_lock(&mu);
    P.clip = on && r > l && b > t;
    P.l = l; P.t = t; P.r = r; P.b = b;
    place(P.x, P.y);
    pthread_mutex_unlock(&mu);
}

static int wants_hold(void) {   /* mu held */
    return P.active && (P.exclusive || (P.clip && (P.blank || P.hidden)));
}
int pointer_wants_hold(void) { int v; LOCKED(v = wants_hold()); return v; }
int pointer_wants_hidden(void) { int v; LOCKED(v = wants_hold() || (P.active && P.hidden)); return v; }

void pointer_hold(int on, int x, int y) { LOCKED(P.held = on != 0; if (on) place(x, y)); }
int pointer_held(int *x, int *y) {
    int v;
    LOCKED(v = P.held; if (v) { *x = (int)lround(P.x); *y = (int)lround(P.y); });
    return v;
}
int pointer_place(int x, int y) { int v; LOCKED(v = P.held; if (v) place(x, y)); return v; }
int pointer_clamp(int *x, int *y) {
    int ox = *x, oy = *y;
    LOCKED(if (P.active && P.clip && !P.held) { *x = (int)limit(ox, P.l, P.r); *y = (int)limit(oy, P.t, P.b); });
    return *x != ox || *y != oy;
}

void pointer_jumped(double dx, double dy) { LOCKED(P.jump_x += dx; P.jump_y += dy); }
void pointer_moved(double dx, double dy, double scale, double k, int *out_dx, int *out_dy) {
    pthread_mutex_lock(&mu);
    dx -= P.jump_x; dy -= P.jump_y;
    P.jump_x = P.jump_y = 0;
    if (P.held && !P.exclusive) place(P.x + dx * k, P.y + dy * k);   /* an exclusive mouse moves no pointer */
    pthread_mutex_unlock(&mu);
    *out_dx = (int)lround(dx * scale);
    *out_dy = (int)lround(dy * scale);
}
