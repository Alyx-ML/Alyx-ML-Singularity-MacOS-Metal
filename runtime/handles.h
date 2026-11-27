/* Kernel object handles. */
#pragma once
#include "rt.h"
#include <dirent.h>

enum HType { H_FREE = 0, H_FILE, H_EVENT, H_MUTEX, H_SEMAPHORE, H_THREAD, H_PROCESS, H_FIND, H_MAPPING, H_CONSOLE };

typedef struct Obj {
    int type;
    int refs;
    char *name;                   /* named objects (CreateEvent/CreateMutex names), UTF-8 */
    /* waitable state, protected by the global wait lock */
    int signaled;
    int manual_reset;
    uint32_t owner_tid, recursion;   /* mutex */
    int32_t count, max_count;        /* semaphore */
    uint32_t exit_code;              /* thread */
    RtThread *thread;
    void *resume_token;
    int suspend_count;
    /* files */
    int fd;
    int append;
    char *host_path;
    /* find */
    DIR *dir;
    char *pattern;                /* lower-cased UTF-8 wildcard */
    char *dir_path;
    /* mapping */
    uint32_t map_size;
    int map_fd;
} Obj;

#define INVALID_HANDLE 0xFFFFFFFFu
#define PSEUDO_PROCESS 0xFFFFFFFFu
#define PSEUDO_THREAD 0xFFFFFFFEu

uint32_t h_new(int type, Obj **out);
Obj *h_get(uint32_t h, int type);    /* type 0 = any */
Obj *h_find_named(int type, const char *name);
void h_ref(Obj *o);
bool h_close(uint32_t h);
uint32_t h_dup(uint32_t h);
uint32_t h_of(Obj *o);

/* waiting */
extern pthread_mutex_t wait_lock;
extern pthread_cond_t wait_cv;
void wait_signal_all(void);          /* call with wait_lock held after changing any signaled state */
uint32_t wait_objects(uint32_t n, const uint32_t *handles, bool all, uint32_t timeout_ms);

/* Windows error codes used across the runtime */
#define ERROR_SUCCESS 0
#define ERROR_FILE_NOT_FOUND 2
#define ERROR_PATH_NOT_FOUND 3
#define ERROR_ACCESS_DENIED 5
#define ERROR_INVALID_HANDLE 6
#define ERROR_NOT_ENOUGH_MEMORY 8
#define ERROR_NO_MORE_FILES 18
#define ERROR_HANDLE_EOF 38
#define ERROR_NOT_SUPPORTED 50
#define ERROR_FILE_EXISTS 80
#define ERROR_INVALID_PARAMETER 87
#define ERROR_INSUFFICIENT_BUFFER 122
#define ERROR_MOD_NOT_FOUND 126
#define ERROR_PROC_NOT_FOUND 127
#define ERROR_ALREADY_EXISTS 183
#define ERROR_ENVVAR_NOT_FOUND 203
#define ERROR_MORE_DATA 234
#define ERROR_NO_MORE_ITEMS 259
#define ERROR_CALL_NOT_IMPLEMENTED 120
#define ERROR_RESOURCE_TYPE_NOT_FOUND 1813
#define ERROR_RESOURCE_NAME_NOT_FOUND 1814

uint32_t errno_to_win(int e);

/* paths (files.c) */
bool win_to_host(const char *win_utf8, char *out, size_t n);       /* full mapping incl. cwd */
void win_full_path(const char *win_utf8, char *out, size_t n);      /* absolute Windows path */
void host_to_win_game(const char *host, char *out, size_t n);
const char *rt_cwd_win(void);
const char *rt_data_root(void);                                    /* host folder for the Windows drives and settings */
bool rt_set_cwd_win(const char *win_utf8);
