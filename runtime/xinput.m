/* xinput1_3.dll: XInput game controllers on Apple's GameController framework (Xbox, PlayStation, Switch Pro
 * and MFi controllers, wired or Bluetooth). Up to four controllers take the XInput slots 0-3 in connection
 * order. Buttons and axes are mapped to the Xbox layout that XInput reports. Rumble uses CoreHaptics.
 * Adapted from Recomp-Framework/runtime/gamepad.m and input.c.
 *   XInputGetState (ordinal 2), XInputSetState (3), XInputGetCapabilities (4), XInputEnable (5),
 *   XInputGetBatteryInformation (7), XInputGetKeystroke (8): the same functions by name too.
 *   XInputEnable(FALSE): XInputGetState reports neutral input (no buttons, centered axes) and rumble stops,
 *   as on Windows. XInputEnable(TRUE) sends the last rumble state again.
 * When a controller connects or disconnects, the top-level windows get WM_DEVICECHANGE (DBT_DEVNODES_CHANGED),
 * as on Windows; games rescan XInput when they get it.
 * GameController delivers its notifications on the main thread. A headless run (SING_HEADLESS=1) has no
 * main-thread event loop, so it reports no controllers. */
#import <GameController/GameController.h>
#import <CoreHaptics/CoreHaptics.h>
#include "rt.h"
#include <pthread.h>
#include <string.h>

extern bool rt_headless;
void win_from_cocoa(uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp);   /* window.c */

#define ERROR_DEVICE_NOT_CONNECTED 1167u
#define ERROR_EMPTY 4306u
#define ERROR_BAD_ARGUMENTS 160u
#define XUSER_MAX_COUNT 4u
#define XUSER_INDEX_ANY 0xFFu

enum {   /* XINPUT_GAMEPAD buttons */
    XB_UP = 0x0001, XB_DOWN = 0x0002, XB_LEFT = 0x0004, XB_RIGHT = 0x0008, XB_START = 0x0010, XB_BACK = 0x0020,
    XB_LTHUMB = 0x0040, XB_RTHUMB = 0x0080, XB_LSHOULDER = 0x0100, XB_RSHOULDER = 0x0200,
    XB_A = 0x1000, XB_B = 0x2000, XB_X = 0x4000, XB_Y = 0x8000,
};

typedef struct {
    GCController *gc;
    CHHapticEngine *engine; id<CHHapticAdvancedPatternPlayer> player; float rumble;
    uint16_t want_l, want_r;   /* the last XInputSetState motor speeds */
    uint32_t packet; uint8_t last[12];
} Pad;
static Pad pads[XUSER_MAX_COUNT];
static pthread_mutex_t pmu = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static int enabled = 1;   /* XInputEnable; pmu */

static void device_change(void) { win_from_cocoa(0, 0x0219, 0x0007, 0); }   /* WM_DEVICECHANGE, DBT_DEVNODES_CHANGED */
static void rumble_locked(Pad *p, float level);

static void assign(GCController *gc) {
    pthread_mutex_lock(&pmu);
    int slot = -1;
    for (int i = 0; i < (int)XUSER_MAX_COUNT; i++) if (pads[i].gc == gc) slot = i;
    for (int i = 0; slot < 0 && i < (int)XUSER_MAX_COUNT; i++) if (!pads[i].gc) slot = i;
    if (slot >= 0 && !pads[slot].gc && gc.extendedGamepad) {
        pads[slot] = (Pad){ .gc = gc };
        gc.playerIndex = (GCControllerPlayerIndex)slot;
        rt_log("[xinput] %s connected as player %d", gc.vendorName.UTF8String ?: "controller", slot + 1);
    }
    pthread_mutex_unlock(&pmu);
    device_change();
}
static void unassign(GCController *gc) {
    pthread_mutex_lock(&pmu);
    for (int i = 0; i < (int)XUSER_MAX_COUNT; i++) if (pads[i].gc == gc) {
        [pads[i].engine stopWithCompletionHandler:nil];
        pads[i] = (Pad){ 0 };
        rt_log("[xinput] player %d disconnected", i + 1);
    }
    pthread_mutex_unlock(&pmu);
    device_change();
}
static void init(void) {
    if (rt_headless) return;
    dispatch_block_t setup = ^{
        /* keep reading controllers while another app is in front (the game polls; macOS would drop input) */
        GCController.shouldMonitorBackgroundEvents = YES;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:GCControllerDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { assign(n.object); }];
        [nc addObserverForName:GCControllerDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { unassign(n.object); }];
        for (GCController *gc in GCController.controllers) assign(gc);
    };
    if ([NSThread isMainThread]) setup(); else dispatch_async(dispatch_get_main_queue(), setup);
}

static int16_t axis(float v) { v = v < -1 ? -1 : v > 1 ? 1 : v; return (int16_t)(v < 0 ? v * 32768.0f : v * 32767.0f); }

/* XINPUT_STATE: dwPacketNumber +0, wButtons +4, bLeftTrigger +6, bRightTrigger +7, sThumbLX/LY/RX/RY +8..+14 */
static int pad_state(uint32_t user, uint8_t out[16]) {
    pthread_mutex_lock(&pmu);
    Pad *p = &pads[user];
    GCExtendedGamepad *g = p->gc.extendedGamepad;
    if (!g) { pthread_mutex_unlock(&pmu); return 0; }
    uint8_t s[12] = {0};
    if (enabled) {
        uint16_t b = 0;
        if (g.dpad.up.pressed) b |= XB_UP;
        if (g.dpad.down.pressed) b |= XB_DOWN;
        if (g.dpad.left.pressed) b |= XB_LEFT;
        if (g.dpad.right.pressed) b |= XB_RIGHT;
        if (g.buttonMenu.pressed) b |= XB_START;          /* Xbox Menu, PlayStation Options, Switch + */
        if (g.buttonOptions.pressed) b |= XB_BACK;        /* Xbox View, PlayStation Share/Create, Switch - */
        if (g.leftThumbstickButton.pressed) b |= XB_LTHUMB;
        if (g.rightThumbstickButton.pressed) b |= XB_RTHUMB;
        if (g.leftShoulder.pressed) b |= XB_LSHOULDER;
        if (g.rightShoulder.pressed) b |= XB_RSHOULDER;
        if (g.buttonA.pressed) b |= XB_A;                 /* bottom face button (Cross on PlayStation) */
        if (g.buttonB.pressed) b |= XB_B;
        if (g.buttonX.pressed) b |= XB_X;
        if (g.buttonY.pressed) b |= XB_Y;
        memcpy(s, &b, 2);
        s[2] = (uint8_t)(g.leftTrigger.value * 255.0f + 0.5f);
        s[3] = (uint8_t)(g.rightTrigger.value * 255.0f + 0.5f);
        int16_t ax[4] = { axis(g.leftThumbstick.xAxis.value), axis(g.leftThumbstick.yAxis.value),
                          axis(g.rightThumbstick.xAxis.value), axis(g.rightThumbstick.yAxis.value) };
        memcpy(s + 4, ax, 8);
    }
    if (memcmp(s, p->last, sizeof s)) { memcpy(p->last, s, sizeof s); p->packet++; }   /* the packet number changes with the state */
    memcpy(out, &p->packet, 4);
    memcpy(out + 4, s, 12);
    pthread_mutex_unlock(&pmu);
    return 1;
}
static int pad_connected(uint32_t user) {
    pthread_mutex_lock(&pmu);
    int r = pads[user].gc.extendedGamepad != nil;
    pthread_mutex_unlock(&pmu);
    return r;
}

/* the two motors (0-65535) become one haptic intensity, played as a continuous event whose intensity
 * follows the game's requests */
static void rumble_locked(Pad *p, float level) {
    if (!p->gc.haptics) return;
    if (!p->engine) {
        if (level <= 0) return;
        p->engine = [p->gc.haptics createEngineWithLocality:GCHapticsLocalityDefault];
        if (!p->engine) { rt_log("[xinput] the controller has no haptic engine: rumble is not available"); return; }
        p->engine.playsHapticsOnly = YES;
        p->engine.autoShutdownEnabled = NO;
        NSError *e = nil;
        if (![p->engine startAndReturnError:&e]) {
            rt_log("[xinput] the haptic engine did not start: %s", e.localizedDescription.UTF8String ?: "unknown error");
            p->engine = nil;
            return;
        }
        CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
            parameters:@[ [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f] ]
            relativeTime:0 duration:3600];
        CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ ev ] parameters:@[] error:&e];
        p->player = pat ? [p->engine createAdvancedPlayerWithPattern:pat error:&e] : nil;
        if (!p->player) {
            rt_log("[xinput] the rumble pattern is not available: %s", e.localizedDescription.UTF8String ?: "unknown error");
            [p->engine stopWithCompletionHandler:nil];
            p->engine = nil;
            return;
        }
    }
    if (level == p->rumble) return;
    NSError *e = nil;
    BOOL ok;
    if (level <= 0) ok = [p->player pauseAtTime:CHHapticTimeImmediate error:&e];
    else {
        CHHapticDynamicParameter *dp = [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl value:level relativeTime:0];
        ok = [p->player sendParameters:@[ dp ] atTime:CHHapticTimeImmediate error:&e];
        if (ok && p->rumble <= 0) {
            if (p->player.isMuted) p->player.isMuted = NO;
            ok = [p->player resumeAtTime:CHHapticTimeImmediate error:&e] || [p->player startAtTime:CHHapticTimeImmediate error:&e];
        }
    }
    if (!ok) { rt_log("[xinput] rumble change failed: %s", e.localizedDescription.UTF8String ?: "unknown error"); return; }
    p->rumble = level;
}
static void apply_rumble_locked(Pad *p) {
    float level = enabled ? (float)(p->want_l > p->want_r ? p->want_l : p->want_r) / 65535.0f : 0.0f;
    @try { rumble_locked(p, level); }
    @catch (NSException *x) { rt_log("[xinput] rumble failed: %s", x.reason.UTF8String ?: "exception"); }
}

/* DWORD XInputGetState(DWORD user, XINPUT_STATE *state) */
static uint32_t get_state(CPU *c) {
    pthread_once(&once, init);
    uint32_t user = ARG(0), out = ARG(1);
    if (user >= XUSER_MAX_COUNT || !out) return ERROR_BAD_ARGUMENTS;
    uint8_t st[16];
    if (!pad_state(user, st)) return ERROR_DEVICE_NOT_CONNECTED;
    memcpy(G(out), st, 16);
    return 0;
}
/* DWORD XInputSetState(DWORD user, XINPUT_VIBRATION *v { wLeftMotorSpeed, wRightMotorSpeed }) */
static uint32_t set_state(CPU *c) {
    pthread_once(&once, init);
    uint32_t user = ARG(0), v = ARG(1);
    if (user >= XUSER_MAX_COUNT || !v) return ERROR_BAD_ARGUMENTS;
    pthread_mutex_lock(&pmu);
    Pad *p = &pads[user];
    uint32_t r = ERROR_DEVICE_NOT_CONNECTED;
    if (p->gc.extendedGamepad) {
        p->want_l = rd16(v);
        p->want_r = rd16(v + 2);
        apply_rumble_locked(p);
        r = 0;
    }
    pthread_mutex_unlock(&pmu);
    return r;
}
/* DWORD XInputGetCapabilities(DWORD user, DWORD flags, XINPUT_CAPABILITIES *caps): Type +0, SubType +1,
 * Flags +2, Gamepad +4 (12 bytes), Vibration +16 (4 bytes): a standard gamepad with each button and axis and
 * both motors */
static uint32_t get_caps(CPU *c) {
    pthread_once(&once, init);
    uint32_t user = ARG(0), flags = ARG(1), p = ARG(2);
    if (user >= XUSER_MAX_COUNT || !p || (flags & ~1u)) return ERROR_BAD_ARGUMENTS;   /* XINPUT_FLAG_GAMEPAD is the only flag */
    if (!pad_connected(user)) return ERROR_DEVICE_NOT_CONNECTED;
    memset(G(p), 0, 20);
    wr8(p, 1); wr8(p + 1, 1); wr16(p + 2, 0);   /* XINPUT_DEVTYPE_GAMEPAD, XINPUT_DEVSUBTYPE_GAMEPAD */
    wr16(p + 4, 0xF3FF); wr8(p + 6, 0xFF); wr8(p + 7, 0xFF);
    for (int i = 0; i < 4; i++) wr16(p + 8 + 2 * i, 0xFFC0);
    wr16(p + 16, 0xFFFF); wr16(p + 18, 0xFFFF);
    return 0;
}
/* void XInputEnable(BOOL enable) */
static uint32_t enable(CPU *c) {
    pthread_once(&once, init);
    pthread_mutex_lock(&pmu);
    enabled = ARG(0) != 0;
    for (uint32_t i = 0; i < XUSER_MAX_COUNT; i++) if (pads[i].gc.extendedGamepad) apply_rumble_locked(&pads[i]);
    pthread_mutex_unlock(&pmu);
    return 0;
}
/* DWORD XInputGetBatteryInformation(DWORD user, BYTE devType, XINPUT_BATTERY_INFORMATION *b { BatteryType, BatteryLevel }) */
static uint32_t get_battery(CPU *c) {
    pthread_once(&once, init);
    uint32_t user = ARG(0), dev = ARG(1) & 0xFF, out = ARG(2);
    if (user >= XUSER_MAX_COUNT || !out || dev > 1) return ERROR_BAD_ARGUMENTS;   /* BATTERY_DEVTYPE_GAMEPAD 0, _HEADSET 1 */
    pthread_mutex_lock(&pmu);
    GCController *gc = pads[user].gc;
    if (!gc.extendedGamepad) { pthread_mutex_unlock(&pmu); return ERROR_DEVICE_NOT_CONNECTED; }
    uint8_t type = 1, level = 3;   /* BATTERY_TYPE_WIRED, BATTERY_LEVEL_FULL */
    if (dev == 1) { type = 0; level = 0; }   /* BATTERY_TYPE_DISCONNECTED: no headset */
    else {
        GCDeviceBattery *bat = gc.battery;
        if (bat && bat.batteryState != GCDeviceBatteryStateUnknown && bat.batteryState != GCDeviceBatteryStateFull) {
            type = 2;   /* BATTERY_TYPE_ALKALINE (any battery) */
            float l = bat.batteryLevel;
            level = l < 0.05f ? 0 : l < 0.35f ? 1 : l < 0.7f ? 2 : 3;
        }
    }
    pthread_mutex_unlock(&pmu);
    wr8(out, type); wr8(out + 1, level);
    return 0;
}
/* DWORD XInputGetKeystroke(DWORD user, DWORD reserved, XINPUT_KEYSTROKE *k): this XInput keeps no keystroke
 * queue, so a connected controller has no keystroke to report (ERROR_EMPTY) */
static uint32_t get_keystroke(CPU *c) {
    pthread_once(&once, init);
    uint32_t user = ARG(0), out = ARG(2);
    if (!out || (user >= XUSER_MAX_COUNT && user != XUSER_INDEX_ANY)) return ERROR_BAD_ARGUMENTS;
    int any = 0;
    for (uint32_t i = 0; i < XUSER_MAX_COUNT; i++) if (user == XUSER_INDEX_ANY || user == i) any |= pad_connected(i);
    return any ? ERROR_EMPTY : ERROR_DEVICE_NOT_CONNECTED;
}

/* The button names of the controller in the first connected slot: 1 DualSense, 2 DualShock 4, 0 all other
 * controllers (Xbox names) and no controller. sing_enh.c uses it for the button names of the game's prompts. */
int xinput_pad_style(void) {
    pthread_once(&once, init);
    pthread_mutex_lock(&pmu);
    int r = 0;
    for (uint32_t i = 0; i < XUSER_MAX_COUNT; i++) {
        GCController *gc = pads[i].gc;
        if (!gc) continue;
        NSString *cat = gc.productCategory;
        r = [cat isEqualToString:GCProductCategoryDualSense] ? 1 : [cat isEqualToString:GCProductCategoryDualShock4] ? 2 : 0;
        break;
    }
    pthread_mutex_unlock(&pmu);
    return r;
}

STDCALL_AS(xinput1_3, _2, "#2", 2) { return get_state(c); }
STDCALL_AS(xinput1_3, _3, "#3", 2) { return set_state(c); }
STDCALL_AS(xinput1_3, _4, "#4", 3) { return get_caps(c); }
STDCALL_AS(xinput1_3, _5, "#5", 1) { return enable(c); }
STDCALL_AS(xinput1_3, _7, "#7", 3) { return get_battery(c); }
STDCALL_AS(xinput1_3, _8, "#8", 3) { return get_keystroke(c); }
STDCALL(xinput1_3, XInputGetState, 2) { return get_state(c); }
STDCALL(xinput1_3, XInputSetState, 2) { return set_state(c); }
STDCALL(xinput1_3, XInputGetCapabilities, 3) { return get_caps(c); }
STDCALL(xinput1_3, XInputEnable, 1) { return enable(c); }
STDCALL(xinput1_3, XInputGetBatteryInformation, 3) { return get_battery(c); }
STDCALL(xinput1_3, XInputGetKeystroke, 3) { return get_keystroke(c); }
