/* Graphics failures that the player must know about (graphics_error.c). For C, Objective-C and C++. */
#pragma once
#ifdef __cplusplus
extern "C" {
#endif

/* fmt: the details, for the log and for GraphicsErrors.txt in the data folder. player: what the failure means for the
 * player, shown in a message once in each run; NULL: no message. The call does not wait for the player. */
void rt_graphics_error(const char *player, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
const char *rt_graphics_message(void);   /* the message of this run, or "" */

#define RT_NO_AA "The selected Anti-Aliasing could not start, so the game runs without it. You can select a different value on " \
                 "the Enhancements page."
#define RT_NO_FG "Frame Generation could not start, so the game runs without it."

#ifdef __cplusplus
}
#endif
