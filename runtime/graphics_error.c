/* Graphics failures that the player must know about: a feature that the player selected did not start, or the GPU did
 * not draw a frame. The builds of the players have no log (rt_log), so these few failures always go to a small file,
 * GraphicsErrors.txt in the data folder, and the first one of a run also shows a message. A run without a failure
 * writes nothing; the first failure of a run replaces the file of an earlier run. */
#include "rt.h"
#include "handles.h"
#include "cocoa.h"
#include <stdio.h>
#include <time.h>

#define MAX_LINES 50   /* a failure that repeats at each frame must not fill the disk */

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static int lines;
static char message[1600];

void rt_graphics_error(const char *player, const char *fmt, ...) {
    char detail[1024], path[1100];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(detail, sizeof detail, fmt, ap);
    va_end(ap);
    rt_log("%s", detail);
    snprintf(path, sizeof path, "%s/GraphicsErrors.txt", rt_data_root());
    int show = 0;
    pthread_mutex_lock(&mu);
    if (lines < MAX_LINES) {
        FILE *f = fopen(path, lines ? "a" : "w");
        if (f) {
            time_t now = time(NULL);
            struct tm tm;
            char when[32];
            strftime(when, sizeof when, "%Y-%m-%d %H:%M:%S", localtime_r(&now, &tm));
            fprintf(f, "%s  %s\n", when, detail);
            fclose(f);
        } else rt_log("cannot write %s", path);
        lines++;
        if (player && !message[0]) {
            if (f) snprintf(message, sizeof message, "%s\n\nThe details are in %s", player, path);
            else snprintf(message, sizeof message, "%s\n\n%s", player, detail);
            show = 1;
        }
    }
    pthread_mutex_unlock(&mu);
    if (show && !rt_headless) cocoa_notice("Graphics problem", message);
}
const char *rt_graphics_message(void) { return message; }
