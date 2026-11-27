/* Modal dialog boxes from dialog templates (DialogBoxParamW, EndDialog, SetDlgItemTextW).
 * The template (DLGTEMPLATE or DLGTEMPLATEEX) becomes a dialog window with child control windows in
 * window.c, and a native panel shows it: push buttons, check boxes, static text, group boxes and edit
 * fields. A button click posts WM_COMMAND(id, BN_CLICKED) to the dialog's thread, whose modal loop gives
 * it to the dialog procedure. A control class other than these makes the dialog fail with an error.
 * A headless run cannot show a dialog: the dialog's text is logged and the run stops. */
#import <AppKit/AppKit.h>
#include "user32.h"
#include "cocoa.h"

extern bool rt_headless;
#define WM_INITDIALOG_ 0x110

typedef struct DlgItem { uint32_t hwnd, id, style; int kind; int32_t x, y, cx, cy; } DlgItem;   /* kind: 0x80 button, 0x81 edit, 0x82 static */
typedef struct Dlg {
    uint32_t hwnd, proc; int nitems; DlgItem items[64];
    int32_t cx, cy; char *title; void *panel; struct Dlg *next;
} Dlg;
static Dlg *dialogs;
static pthread_mutex_t dmu = PTHREAD_MUTEX_INITIALIZER;
static Dlg *dlg_of(uint32_t h) {
    pthread_mutex_lock(&dmu);
    Dlg *d = dialogs;
    while (d && d->hwnd != h) d = d->next;
    pthread_mutex_unlock(&dmu);
    return d;
}

/* ---------------- the dialog window procedure (DefDlgProc) ---------------- */
static uint32_t def_dlg_thunk;
static void def_dlg_proc(CPU *restrict c) {
    uint32_t h = ARG(0), msg = ARG(1), wp = ARG(2), lp = ARG(3);
    Dlg *d = dlg_of(h);
    uint32_t r = 0;
    if (d) {
        uint32_t handled = win_call_proc(c, d->proc, h, msg, wp, lp);
        if (handled) r = msg == WM_INITDIALOG_ ? handled : 1;
        else if (msg == WM_CLOSE) { win_dialog_end(h, 2); r = 0; }   /* IDCANCEL */
        else r = win_def_proc(c, h, msg, wp, lp);
    } else r = win_def_proc(c, h, msg, wp, lp);
    c->eax = r;
    c->esp += 4 + 16;
}
static uint32_t def_ctl_thunk;
static void def_ctl_proc(CPU *restrict c) {
    c->eax = win_def_proc(c, ARG(0), ARG(1), ARG(2), ARG(3));
    c->esp += 4 + 16;
}

/* ---------------- template parsing ---------------- */
static uint32_t align4(uint32_t p) { return (p + 3) & ~3u; }
/* sz_Or_Ord: 0 (none), 0xFFFF + ordinal, or a UTF-16 string; returns the next address */
static uint32_t sz_or_ord(uint32_t p, uint32_t *ord, uint32_t *str) {
    uint16_t w = rd16(p);
    *ord = 0; *str = 0;
    if (w == 0) return p + 2;
    if (w == 0xFFFF) { *ord = rd16(p + 2); return p + 4; }
    *str = p;
    return p + 2 * ((uint32_t)gwcslen(p) + 1);
}
static int class_kind(uint32_t ord, uint32_t str) {
    if (ord) return (int)ord;
    char *s = gwcs_to_utf8(str);
    int k = 0;
    if (s) {
        if (!strcasecmp(s, "Button")) k = 0x80; else if (!strcasecmp(s, "Edit")) k = 0x81; else if (!strcasecmp(s, "Static")) k = 0x82;
        else rt_log("[user32] dialog control class \"%s\" is not supported", s);
    }
    free(s);
    return k;
}

/* ---------------- the native panel ---------------- */
@interface RTDlgTarget : NSObject
@property uint32_t hdlg;
@end
@implementation RTDlgTarget
- (void)clicked:(NSButton *)b { win_post(self.hdlg, WM_COMMAND, (uint32_t)b.tag & 0xFFFF, (uint32_t)(uintptr_t)b.tag >> 16); }
@end
static NSMutableDictionary<NSNumber *, NSView *> *ctl_views;   /* control hwnd -> view (main thread) */
static NSMutableDictionary<NSNumber *, RTDlgTarget *> *targets;
static NSString *ns_text(const char *s) { NSString *t = s ? [NSString stringWithUTF8String:s] : nil; return t ?: @""; }
/* dialog units -> pixels for 8 pt Tahoma (6 x 13 base units); panel points are these pixels 1:1 */
static int32_t du_x(int32_t v) { return v * 6 / 4; }
static int32_t du_y(int32_t v) { return v * 13 / 8; }

static void panel_show(Dlg *d) {
    /* the current geometry: the dialog procedure may have moved and sized the controls */
    int cw, ch;
    if (win_client_size(d->hwnd, &cw, &ch)) { d->cx = cw; d->cy = ch; }
    for (int i = 0; i < d->nitems; i++) win_child_rect(d->items[i].hwnd, &d->items[i].x, &d->items[i].y, &d->items[i].cx, &d->items[i].cy);
    NSMutableArray *texts = [NSMutableArray array];
    for (int i = 0; i < d->nitems; i++) [texts addObject:ns_text(win_title(d->items[i].hwnd))];
    NSString *title = ns_text(d->title);
    __block void *res = NULL;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (!ctl_views) { ctl_views = [NSMutableDictionary dictionary]; targets = [NSMutableDictionary dictionary]; }
        double W = d->cx, H = d->cy;
        NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, W, H) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        p.title = title; p.releasedWhenClosed = NO; p.level = NSModalPanelWindowLevel; p.hidesOnDeactivate = NO;
        NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
        RTDlgTarget *tg = [RTDlgTarget new]; tg.hdlg = d->hwnd; targets[@(d->hwnd)] = tg;
        for (int i = 0; i < d->nitems; i++) {
            DlgItem *it = &d->items[i];
            NSRect fr = NSMakeRect(it->x, H - (it->y + it->cy), it->cx, it->cy);
            NSView *v = nil;
            uint32_t bs = it->style & 0xF;
            if (it->kind == 0x80 && (bs == 0 || bs == 1)) {
                NSButton *b = [NSButton buttonWithTitle:texts[i] target:tg action:@selector(clicked:)];
                b.frame = fr; b.tag = (NSInteger)(it->id | (uint64_t)it->hwnd << 16);
                if (bs == 1) b.keyEquivalent = @"\r";
                v = b;
            } else if (it->kind == 0x80 && (bs == 2 || bs == 3)) {
                NSButton *b = [NSButton checkboxWithTitle:texts[i] target:tg action:@selector(clicked:)];
                b.frame = fr; b.tag = (NSInteger)(it->id | (uint64_t)it->hwnd << 16); v = b;
            } else if (it->kind == 0x80 && bs == 7) {
                NSBox *b = [[NSBox alloc] initWithFrame:fr]; b.title = texts[i]; v = b;
            } else if (it->kind == 0x82) {
                NSTextField *t = [NSTextField wrappingLabelWithString:texts[i]]; t.frame = fr; v = t;
            } else if (it->kind == 0x81) {
                NSTextField *t = [NSTextField textFieldWithString:texts[i]]; t.frame = fr; t.editable = !(it->style & 0x800); v = t;   /* ES_READONLY */
            }
            if (!v) continue;
            v.hidden = !(it->style & WS_VISIBLE);
            [root addSubview:v];
            ctl_views[@(it->hwnd)] = v;
        }
        p.contentView = root;
        [p center];
        [NSApp activateIgnoringOtherApps:YES];
        [p makeKeyAndOrderFront:nil];
        res = (__bridge_retained void *)p;
    });
    d->panel = res;
}
static void panel_close(Dlg *d) {
    void *pp = d->panel;
    uint32_t hd = d->hwnd;
    NSMutableArray<NSNumber *> *hw = [NSMutableArray array];
    for (int i = 0; i < d->nitems; i++) [hw addObject:@(d->items[i].hwnd)];
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSPanel *p = (__bridge_transfer NSPanel *)pp;
        [p orderOut:nil]; [p close];
        [ctl_views removeObjectsForKeys:hw];
        [targets removeObjectForKey:@(hd)];
    });
}
/* a control's text changed (WM_SETTEXT): update its view */
void user32_dialog_text_changed(uint32_t hwnd) {
    if (rt_headless) return;
    NSString *t = ns_text(win_title(hwnd));
    dispatch_async(dispatch_get_main_queue(), ^{
        NSView *v = ctl_views[@(hwnd)];
        if ([v isKindOfClass:[NSButton class]]) ((NSButton *)v).title = t;
        else if ([v isKindOfClass:[NSTextField class]]) ((NSTextField *)v).stringValue = t;
        else if ([v isKindOfClass:[NSBox class]]) ((NSBox *)v).title = t;
    });
}

/* DialogBoxParamW(hinst, template, parent, dlgproc, param) -> EndDialog's result, or -1 */
STDCALL(user32, DialogBoxParamW, 5) {
    uint32_t hinst = ARG(0), name = ARG(1), parent = ARG(2), proc = ARG(3), param = ARG(4);
    uint32_t size, t = rt_resource(hinst, name, 5 /* RT_DIALOG */, &size);
    if (!t) return 0xFFFFFFFFu;
    if (!def_dlg_thunk) { def_dlg_thunk = rt_thunk_address(def_dlg_proc, "user32.dll", "DefDlgProcW"); def_ctl_thunk = rt_thunk_address(def_ctl_proc, "user32.dll", "DefWindowProcW"); }
    int ex = rd16(t) == 1 && rd16(t + 2) == 0xFFFF;
    uint32_t style, count, p;
    int16_t x, y, cx, cy;
    if (ex) { style = rd32(t + 12); count = rd16(t + 16); x = (int16_t)rd16(t + 18); y = (int16_t)rd16(t + 20); cx = (int16_t)rd16(t + 22); cy = (int16_t)rd16(t + 24); p = t + 26; }
    else { style = rd32(t); count = rd16(t + 8); x = (int16_t)rd16(t + 10); y = (int16_t)rd16(t + 12); cx = (int16_t)rd16(t + 14); cy = (int16_t)rd16(t + 16); p = t + 18; }
    (void)x; (void)y;
    uint32_t ord, menu_s, cls_s, title_s;
    p = sz_or_ord(p, &ord, &menu_s);
    if (ord || menu_s) { rt_log("[user32] dialog %u has a menu, which is not supported", name); rt_set_last_error(ERROR_NOT_SUPPORTED); return 0xFFFFFFFFu; }
    p = sz_or_ord(p, &ord, &cls_s);
    p = sz_or_ord(p, &ord, &title_s);
    if (style & 0x40) {   /* DS_SETFONT: point size (and weight, italic, charset for DLGTEMPLATEEX), face */
        p += ex ? 6 : 2;
        p += 2 * ((uint32_t)gwcslen(p) + 1);
    }
    Dlg *d = calloc(1, sizeof *d);
    if (!d) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0xFFFFFFFFu; }
    d->proc = proc; d->cx = du_x(cx); d->cy = du_y(cy);
    d->title = title_s ? gwcs_to_utf8(title_s) : strdup("");
    /* the panel draws the frame: the dialog window itself has none, so its client area is the template size */
    int32_t sr[4]; display_primary_rect(sr);
    uint32_t hdlg = win_create(c, 0, 0, title_s, (style & ~(WS_VISIBLE | WS_CAPTION | WS_THICKFRAME)) | WS_POPUP,
                               (sr[2] - d->cx) / 2, (sr[3] - d->cy) / 2, d->cx, d->cy, parent, 0, hinst, param, 1, def_dlg_thunk, 1);
    if (!hdlg) { free(d->title); free(d); return 0xFFFFFFFFu; }
    d->hwnd = hdlg;
    pthread_mutex_lock(&dmu); d->next = dialogs; dialogs = d; pthread_mutex_unlock(&dmu);
    int ok = 1;
    for (uint32_t i = 0; i < count && i < 64; i++) {
        p = align4(p);
        DlgItem *it = &d->items[d->nitems];
        uint32_t ist;
        if (ex) { ist = rd32(p + 8); it->x = (int16_t)rd16(p + 12); it->y = (int16_t)rd16(p + 14); it->cx = (int16_t)rd16(p + 16); it->cy = (int16_t)rd16(p + 18); it->id = rd32(p + 20); p += 24; }
        else { ist = rd32(p); it->x = (int16_t)rd16(p + 8); it->y = (int16_t)rd16(p + 10); it->cx = (int16_t)rd16(p + 12); it->cy = (int16_t)rd16(p + 14); it->id = rd16(p + 16); p += 18; }
        uint32_t cord, cstr, tord, tstr;
        p = sz_or_ord(p, &cord, &cstr);
        p = sz_or_ord(p, &tord, &tstr);
        uint16_t extra = rd16(p); p += 2 + extra;
        it->style = ist; it->kind = class_kind(cord, cstr);
        uint32_t bs = ist & 0xF;
        if (it->kind != 0x81 && it->kind != 0x82 && !(it->kind == 0x80 && (bs == 0 || bs == 1 || bs == 2 || bs == 3 || bs == 7))) {
            rt_log("[user32] dialog %u: control %u (class 0x%x, style 0x%x) is not supported", name, it->id, it->kind, ist);
            ok = 0; break;
        }
        it->x = du_x(it->x); it->y = du_y(it->y); it->cx = du_x(it->cx); it->cy = du_y(it->cy);
        it->hwnd = win_create(c, 0, 0, tstr, ist | WS_CHILD, it->x, it->y, it->cx, it->cy, hdlg, it->id, hinst, 0, 1, def_ctl_thunk, 0);
        if (!it->hwnd) { ok = 0; break; }
        d->nitems++;
    }
    uint32_t result = 0xFFFFFFFFu;
    if (ok) {
        uint32_t first = d->nitems ? d->items[0].hwnd : 0;
        win_send(c, hdlg, WM_INITDIALOG_, first, param);
        uint32_t r;
        if (win_dialog_done(hdlg, &r) == 1) result = r;   /* ended during WM_INITDIALOG */
        else if (rt_headless) {
            char text[2048] = ""; size_t n = 0;
            for (int i = 0; i < d->nitems; i++) {
                const char *s = win_title(d->items[i].hwnd);
                if (s && d->items[i].kind == 0x82) n += (size_t)snprintf(text + n, n < sizeof text ? sizeof text - n : 0, "%s ", s);
            }
            rt_fatal("the game shows dialog %u (\"%s\"), which a headless run cannot answer: %s", name, d->title, text);
        } else {
            panel_show(d);
            uint32_t sp = c->esp; c->esp -= 32;
            uint32_t m = c->esp;
            while (win_dialog_done(hdlg, &r) == 0) {
                if (!win_get_message(c, m, 0, 0, 0)) { win_post_quit(rd32(m + 8)); break; }   /* WM_QUIT ends the dialog and is posted again */
                win_dispatch(c, m);
            }
            c->esp = sp;
            if (win_dialog_done(hdlg, &r) == 1) result = r;
            panel_close(d);
        }
    } else rt_set_last_error(ERROR_NOT_SUPPORTED);
    win_destroy(c, hdlg);
    pthread_mutex_lock(&dmu);
    for (Dlg **q = &dialogs; *q; q = &(*q)->next) if (*q == d) { *q = d->next; break; }
    pthread_mutex_unlock(&dmu);
    free(d->title); free(d);
    return result;
}
STDCALL(user32, EndDialog, 2) {
    if (!win_is_dialog(ARG(0))) { rt_set_last_error(1400); return 0; }
    win_dialog_end(ARG(0), ARG(1));
    return 1;
}
STDCALL(user32, SetDlgItemTextW, 3) {
    uint32_t h = win_find_child_id(ARG(0), ARG(1));
    if (!h) { rt_set_last_error(1421); return 0; }   /* ERROR_CONTROL_ID_NOT_FOUND */
    return win_send(c, h, WM_SETTEXT, 0, ARG(2));
}
