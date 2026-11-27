/* Shared definitions of the user32/gdi32 implementation (window.c, gdi.c, user32_misc.c, dialog.m). */
#pragma once
#include "rt.h"
#include "handles.h"

enum {
    WM_CREATE = 1, WM_DESTROY = 2, WM_MOVE = 3, WM_SIZE = 5, WM_ACTIVATE = 6, WM_SETFOCUS = 7, WM_KILLFOCUS = 8,
    WM_SETTEXT = 0xC, WM_GETTEXT = 0xD, WM_GETTEXTLENGTH = 0xE, WM_PAINT = 0xF, WM_CLOSE = 0x10, WM_QUIT = 0x12,
    WM_ERASEBKGND = 0x14, WM_SHOWWINDOW = 0x18, WM_ACTIVATEAPP = 0x1C, WM_SETCURSOR = 0x20, WM_MOUSEACTIVATE = 0x21,
    WM_GETMINMAXINFO = 0x24, WM_WINDOWPOSCHANGED = 0x47, WM_SETFONT = 0x30,
    WM_NCCREATE = 0x81, WM_NCDESTROY = 0x82, WM_NCHITTEST = 0x84, WM_NCACTIVATE = 0x86,
    WM_KEYDOWN = 0x100, WM_KEYUP = 0x101, WM_CHAR = 0x102, WM_SYSKEYDOWN = 0x104, WM_SYSKEYUP = 0x105, WM_SYSCHAR = 0x106,
    WM_INITDIALOG = 0x110, WM_COMMAND = 0x111, WM_SYSCOMMAND = 0x112, WM_TIMER = 0x113, WM_MOUSEMOVE = 0x200,
    WM_CAPTURECHANGED = 0x215, WM_HOTKEY = 0x312,
};
#define WS_POPUP 0x80000000u
#define WS_CHILD 0x40000000u
#define WS_MINIMIZE 0x20000000u
#define WS_VISIBLE 0x10000000u
#define WS_DISABLED 0x08000000u
#define WS_MAXIMIZE 0x01000000u
#define WS_CAPTION 0x00C00000u
#define WS_THICKFRAME 0x00040000u
#define WS_MINIMIZEBOX 0x00020000u
#define CW_USEDEFAULT ((int32_t)0x80000000)
#define DESKTOP_HWND 0x10010u
#define HWND_MESSAGE 0xFFFFFFFDu
#define HWND_BROADCAST 0xFFFFu
#define HWND_BASE 0x100000u
#define MAXW 4096

#define SWP_NOSIZE 0x1u
#define SWP_NOMOVE 0x2u
#define SWP_NOZORDER 0x4u
#define SWP_NOACTIVATE 0x10u
#define SWP_FRAMECHANGED 0x20u
#define SWP_SHOWWINDOW 0x40u
#define SWP_HIDEWINDOW 0x80u

#define GWL_WNDPROC (-4)
#define GWL_HINSTANCE (-6)
#define GWL_HWNDPARENT (-8)
#define GWL_ID (-12)
#define GWL_STYLE (-16)
#define GWL_EXSTYLE (-20)
#define GWL_USERDATA (-21)

enum { VK_SHIFT = 0x10, VK_CONTROL = 0x11, VK_MENU = 0x12, VK_CAPITAL = 0x14, VK_F4 = 0x73, VK_F10 = 0x79,
       VK_LSHIFT = 0xA0, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL, VK_LMENU, VK_RMENU };

/* window.c */
uint32_t win_call_proc(CPU *c, uint32_t proc, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp);
uint32_t win_send(CPU *c, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp);
uint32_t win_def_proc(CPU *c, uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp);
uint32_t win_create(CPU *c, uint32_t ex, uint32_t clsname, uint32_t title, uint32_t style, int32_t x, int32_t y,
                    int32_t ww, int32_t hh, uint32_t parent, uint32_t menu, uint32_t inst, uint32_t param, int wide,
                    uint32_t proc_override, int dialog);
void win_destroy(CPU *c, uint32_t h);
uint32_t win_get_message(CPU *c, uint32_t m, uint32_t h, uint32_t mn, uint32_t mx);
uint32_t win_dispatch(CPU *c, uint32_t m);
void win_post(uint32_t h, uint32_t msg, uint32_t wp, uint32_t lp);
void win_post_quit(uint32_t code);
int win_post_thread(uint32_t tid, uint32_t msg, uint32_t wp, uint32_t lp);   /* PostThreadMessage; 0 if the thread does not exist */
void *win_native(uint32_t h);                     /* NSWindow of the top-level window that contains h */
int win_client_size(uint32_t h, int *cw, int *ch);
int win_exists(uint32_t h);
uint32_t win_parent(uint32_t h);
uint32_t win_id(uint32_t h);
uint32_t win_style(uint32_t h);
const char *win_title(uint32_t h);
void win_child_rect(uint32_t h, int32_t *x, int32_t *y, int32_t *cw, int32_t *ch);
uint32_t win_find_child_id(uint32_t parent, uint32_t id);
void win_dialog_end(uint32_t h, uint32_t result);
int win_dialog_done(uint32_t h, uint32_t *result);
int win_is_dialog(uint32_t h);
void user32_key_info(uint16_t mac, uint32_t *vk, uint32_t *scan, int *ext);
int user32_key_down(int vk);

/* gdi.c */
uint32_t user32_begin_paint(CPU *c, uint32_t hwnd, uint32_t ps);
void user32_end_paint(uint32_t hwnd);
void gdi_window_destroyed(uint32_t hwnd);
int gdi_window_needs_paint(uint32_t hwnd);
void gdi_window_invalidate(uint32_t hwnd);
void gdi_window_detach(uint32_t hwnd);           /* Direct3D now presents into this window: drop the GDI image */
uint32_t gdi_bitmap_from_bmp(const uint8_t *data, size_t n, int dib_section);   /* a BMP file image -> HBITMAP */
void *user32_cursor_native(uint32_t hcursor);    /* NSCursor of a cursor handle (user32_misc.c), NULL = arrow */

/* user32_misc.c */
void display_primary_rect(int32_t r[4]);          /* the primary display in pixels (emulated mode included) */
void display_native_size(int *w, int *h);          /* the native primary display mode in pixels */
void display_set_mode(int32_t w, int32_t h);       /* emulate a display mode (ChangeDisplaySettings); 0 x 0 = native */
void win_cursor_client(uint32_t h, int *x, int *y); /* the cursor position in client pixels of window h */
void display_virtual_rect(int32_t r[4]);
int user32_hotkey(uint32_t vk);                   /* a key press that is a registered hot key posts WM_HOTKEY */
int gdi_fill_with_brush(uint32_t hwnd, uint32_t brush);   /* gdi.c: WM_ERASEBKGND with a class brush */

/* dialog.m */
void user32_dialog_text_changed(uint32_t hwnd);
