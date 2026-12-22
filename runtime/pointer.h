/* The mouse pointer of the game (pointer.c): what the game asked for, and what the Mac pointer must do for it.
 * No AppKit here: window.c and dinput.c report the requests of the game, cocoa.m moves the Mac pointer
 * (cocoa_pointer_update), and tests/rt_tests.c tests the rules. All functions are safe on any thread.
 *
 * The Mac pointer is held (hidden, and it does not follow the mouse) while the game keeps the pointer in its window
 * (ClipCursor) and shows no pointer image: during play, and in the full-screen menus, where the game draws its own
 * pointer. Then only the distance of each movement counts, so the camera can turn without an end. The game's pointer
 * position goes on here, inside the clip rectangle, as on Windows.
 * Positions are guest pixels of the screen; distances of the Mac are points. */
#pragma once

/* what the game and the window ask for */
void pointer_set_active(int active);       /* a game window has the keyboard, and the app is the active app */
void pointer_set_image(int blank);         /* SetCursor: blank = the game set no pointer image */
void pointer_set_shown(int shown);         /* ShowCursor: the display counter is 0 or more */
void pointer_set_clip(int on, int l, int t, int r, int b);   /* ClipCursor */
void pointer_set_exclusive(int on);        /* an exclusive DirectInput mouse is acquired */

/* what the Mac pointer must do now */
int pointer_wants_hold(void);
int pointer_wants_hidden(void);

/* what the Mac pointer does */
void pointer_hold(int on, int x, int y);   /* it is held or released; x, y: the game's pointer position (on = 1) */
int pointer_held(int *x, int *y);          /* 1: it is held, and x, y is the game's pointer position */
int pointer_place(int x, int y);           /* SetCursorPos: 1 when the pointer is held and took the new position */
/* The nearest position in the clip rectangle for a pointer that follows the mouse; 1 when x, y was outside. */
int pointer_clamp(int *x, int *y);
/* The Mac pointer jumped by dx, dy points (CGWarpMouseCursorPosition). macOS adds this jump to the distance of the
 * next mouse movement, and pointer_moved takes it out again. */
void pointer_jumped(double dx, double dy);
/* A mouse movement of dx, dy points as macOS reports it. The result is the movement of the mouse alone, in pixels of
 * the display (scale: pixels per point). A held pointer changes the game's position (k: guest pixels per point). */
void pointer_moved(double dx, double dy, double scale, double k, int *out_dx, int *out_dy);
