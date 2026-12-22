/* AppKit side of the window system (cocoa.m), used by window.c, gdi.c, display.c and the D3D9 device.
 * Coordinates are Windows-style pixels: origin at the top-left of the primary display, y down.
 * The cocoa_window_* calls may come from any thread. The work runs on the main thread, which must
 * be pumping messages (PeekMessage/GetMessage) for a call from another thread to finish.
 * Ported from Recomp-Framework/runtime/cocoa.h (32-bit window handles). */
#pragma once
#include <stdint.h>

int  cocoa_is_main_thread(void);
int  cocoa_active(void);                       /* an NSWindow exists */
void cocoa_pump(int wait_ms);                  /* main thread: handle AppKit events, waiting up to wait_ms for the first */

void *cocoa_window_new(uint32_t hwnd, int x, int y, int cw, int ch, int titled, int resizable, int minimizable, const char *title);
void cocoa_window_free(void *w);
void cocoa_window_show(void *w, int show, int activate);
void cocoa_window_minimize(void *w, int minimize);
void cocoa_window_zoom(void *w, int zoom);
void cocoa_window_state(void *w, int *minimized, int *zoomed, int *visible);
void cocoa_window_set_style(void *w, int titled, int resizable, int minimizable);
void cocoa_window_set_client(void *w, int x, int y, int cw, int ch);   /* client rect, screen pixels */
void cocoa_window_get_client(void *w, int *x, int *y, int *cw, int *ch);
void cocoa_window_set_title(void *w, const char *title);
void cocoa_window_activate(void *w);
void *cocoa_window_layer(void *w);             /* the CAMetalLayer behind the client area */
/* GDI painting: show a BGRA image (top row first, width*4 bytes per row) over the client area; NULL bits removes it */
void cocoa_window_set_gdi_image(void *w, const uint8_t *bgra, int width, int height);
void cocoa_frame_insets(int titled, int resizable, int *l, int *t, int *r, int *b);
void cocoa_set_virtual_screen(int w, int h);   /* emulated primary display mode (0, 0 = native) */
void cocoa_primary_px(int *w, int *h);         /* native primary display size in pixels */
/* modal alert; returns the index of the pressed button (0 = first) */
int  cocoa_alert(const char *title, const char *text, int critical, int nbuttons, const char *const *buttons);
/* the same alert with one button, without a wait: the caller goes on, and the alert opens on the main thread */
void cocoa_notice(const char *title, const char *text);
char *cocoa_clipboard_text(void);              /* malloc'd UTF-8 text on the pasteboard, or NULL */
void cocoa_clipboard_set_text(const char *utf8);
void cocoa_clipboard_clear(void);

void cocoa_cursor_pos(int *x, int *y);
void cocoa_set_cursor_pos(int x, int y);
void cocoa_pointer_update(void);               /* apply the state of pointer.h to the Mac pointer */
void *cocoa_cursor_system(int id);             /* NSCursor for an IDC_* resource id (retained), NULL if none */
void *cocoa_cursor_new(const uint8_t *bgra, int w, int h, int hx, int hy);   /* custom cursor from a BGRA image (retained) */
void cocoa_cursor_set(void *cursor, int blank);   /* NULL = system arrow; blank = no cursor image */
void cocoa_mouse_delta(int *dx, int *dy);      /* raw motion accumulated since the last call, pixels */
double cocoa_refresh_hz(void);
int cocoa_vsync(double *ts, double *period);   /* the last display refresh and the refresh interval (CACurrentMediaTime seconds); 0 if none */

/* implemented by window.c; called on the main thread while cocoa_pump runs */
void win_from_cocoa(uint32_t hwnd, uint32_t msg, uint32_t wparam, uint32_t lparam);
void win_key_from_cocoa(uint32_t hwnd, uint16_t mac_keycode, int down, int repeat, const uint16_t *chars, int nchars);
void win_set_key(int vk, int down);
void win_relayout(void);   /* re-apply every top-level window's rect (after a display mode change) */

/* DirectInput feeds (dinput.c) */
void di_key(uint32_t scan, int ext, int down);
void di_mouse_move(int dx, int dy);
void di_mouse_wheel(int dz);
void di_mouse_button(int button, int down);
