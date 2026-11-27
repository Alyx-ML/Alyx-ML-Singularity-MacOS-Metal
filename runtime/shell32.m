/* shell32.dll: CommandLineToArgvW, SHGetFolderPathW, ShellExecuteW.
 * Known folders are Windows paths on drive C:, which files.c maps into the runtime's data folder
 * (~/Library/Application Support/SingularityMac/drive_c). */
#include "handles.h"
#import <AppKit/AppKit.h>
#include <errno.h>
#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

extern bool rt_headless;

/* CommandLineToArgvW(lpCmdLine, pNumArgs): one LocalAlloc block holding the pointer array and the strings.
 * Parsing follows the Windows rules: the program name ends at the first space or the closing quote;
 * then 2n backslashes + quote -> n backslashes and a quote toggles quoting; 2n+1 backslashes + quote ->
 * n backslashes and a literal quote; "" inside quotes -> a literal quote. */
STDCALL(shell32, CommandLineToArgvW, 2) {
    uint32_t cl = ARG(0), pn = ARG(1);
    if (!pn) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    size_t len = cl ? gwcslen(cl) : 0;
    if (len > (1u << 20)) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint16_t *in = calloc(len + 1, 2), *out = calloc(len + 2, 2);
    uint32_t *starts = calloc(len / 2 + 2, sizeof *starts);
    if (!in || !out || !starts) { free(in); free(out); free(starts); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    for (size_t i = 0; i < len; i++) in[i] = rd16(cl + 2 * (uint32_t)i);
    uint32_t argc = 0; size_t o = 0, i = 0;
    if (!len) {
        /* an empty command line gives the program path (rt_module_path is the Windows path) */
        const char *w = rt_module_path(rt_main_module());
        uint16_t *tmp = calloc(1024, 2);
        if (!tmp) { free(in); free(out); free(starts); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
        size_t n = utf8_to_utf16(w ? w : "", tmp, 1023);
        free(out);
        out = tmp; o = n; out[o++] = 0;
        starts[argc++] = 0;
    } else {
        /* program name */
        starts[argc++] = 0;
        if (in[0] == '"') { i = 1; while (i < len && in[i] != '"') out[o++] = in[i++]; if (i < len) i++; }
        else while (i < len && in[i] != ' ' && in[i] != '\t') out[o++] = in[i++];
        out[o++] = 0;
        for (;;) {
            while (i < len && (in[i] == ' ' || in[i] == '\t')) i++;
            if (i >= len) break;
            starts[argc++] = (uint32_t)o;
            int quoted = 0;
            while (i < len) {
                if (!quoted && (in[i] == ' ' || in[i] == '\t')) break;
                if (in[i] == '\\') {
                    size_t nb = 0;
                    while (i < len && in[i] == '\\') { nb++; i++; }
                    if (i < len && in[i] == '"') {
                        for (size_t k = 0; k < nb / 2; k++) out[o++] = '\\';
                        if (nb & 1) { out[o++] = '"'; i++; }
                    } else for (size_t k = 0; k < nb; k++) out[o++] = '\\';
                } else if (in[i] == '"') {
                    if (quoted && i + 1 < len && in[i + 1] == '"') { out[o++] = '"'; i += 2; }
                    else { quoted = !quoted; i++; }
                } else out[o++] = in[i++];
            }
            out[o++] = 0;
        }
    }
    uint32_t total = 4 * argc + 4 + 2 * (uint32_t)o;
    uint32_t blk = gmalloc(total);
    if (!blk) { free(in); free(out); free(starts); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    uint32_t sbase = blk + 4 * argc + 4;
    for (uint32_t k = 0; k < argc; k++) wr32(blk + 4 * k, sbase + 2 * starts[k]);
    wr32(blk + 4 * argc, 0);
    for (size_t k = 0; k < o; k++) wr16(sbase + 2 * (uint32_t)k, out[k]);
    wr32(pn, argc);
    free(in); free(out); free(starts);
    return blk;
}

/* SHGetFolderPathW(hwnd, csidl, hToken, dwFlags, pszPath[MAX_PATH]) */
static bool mkdirs(const char *win) {
    char host[2048];
    if (!win_to_host(win, host, sizeof host)) return false;
    for (char *p = host + 1; ; p++) {
        if (*p == '/' || !*p) {
            char s = *p; *p = 0;
            struct stat st;
            if (stat(host, &st) != 0 && mkdir(host, 0755) != 0 && errno != EEXIST) return false;
            *p = s;
            if (!s) break;
        }
    }
    return true;
}
STDCALL(shell32, SHGetFolderPathW, 5) {
    uint32_t csidl = ARG(1), out = ARG(4);
    if (!out) return 0x80070057u;   /* E_INVALIDARG */
    struct passwd *pw = getpwuid(getuid());
    const char *user = pw && pw->pw_name ? pw->pw_name : "Player";
    char path[512];
    switch (csidl & 0xFF) {
    case 0x05: snprintf(path, sizeof path, "C:\\Users\\%s\\Documents", user); break;                  /* CSIDL_PERSONAL */
    case 0x1A: snprintf(path, sizeof path, "C:\\Users\\%s\\AppData\\Roaming", user); break;           /* CSIDL_APPDATA */
    case 0x1C: snprintf(path, sizeof path, "C:\\Users\\%s\\AppData\\Local", user); break;             /* CSIDL_LOCAL_APPDATA */
    case 0x23: snprintf(path, sizeof path, "C:\\ProgramData"); break;                                  /* CSIDL_COMMON_APPDATA */
    case 0x2E: snprintf(path, sizeof path, "C:\\Users\\Public\\Documents"); break;                     /* CSIDL_COMMON_DOCUMENTS */
    case 0x28: snprintf(path, sizeof path, "C:\\Users\\%s", user); break;                              /* CSIDL_PROFILE */
    default:
        rt_log("[shell32] SHGetFolderPathW(CSIDL 0x%x) is not supported", csidl);
        wr16(out, 0);
        return 0x80070057u;
    }
    /* the folders exist on a Windows system; create them in the data folder */
    if (!mkdirs(path)) { rt_log("[shell32] cannot create %s", path); wr16(out, 0); return 0x80070005u; }   /* E_ACCESSDENIED */
    utf8_to_gwcs(path, out, 260);
    return 0;   /* S_OK */
}

/* ShellExecuteW(hwnd, lpOperation, lpFile, lpParameters, lpDirectory, nShowCmd): opens a URL or a file
 * with its macOS default application. Returns a value greater than 32 on success. */
STDCALL(shell32, ShellExecuteW, 6) {
    char *op = ARG(1) ? gwcs_to_utf8(ARG(1)) : strdup("open");
    char *file = ARG(2) ? gwcs_to_utf8(ARG(2)) : NULL;
    char *params = ARG(3) ? gwcs_to_utf8(ARG(3)) : NULL;
    uint32_t r = 42;
    if (!file || !op) r = 2;   /* SE_ERR_FNF */
    else if (strcasecmp(op, "open") && strcasecmp(op, "explore")) { rt_log("[shell32] ShellExecuteW: operation \"%s\" is not supported", op); r = 31; }   /* SE_ERR_NOASSOC */
    else if (params && *params) { rt_log("[shell32] ShellExecuteW(%s %s): starting programs with parameters is not supported", file, params); r = 31; }
    else if (rt_headless) { rt_log("[shell32] ShellExecuteW(%s): a headless run does not open other applications", file); r = 5; }   /* SE_ERR_ACCESSDENIED */
    else {
        NSURL *url = nil;
        if (strstr(file, "://") || !strncasecmp(file, "mailto:", 7)) url = [NSURL URLWithString:[NSString stringWithUTF8String:file]];
        else {
            char host[2048];
            if (win_to_host(file, host, sizeof host)) url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:host]];
        }
        __block BOOL ok = NO;
        if (url) {
            NSURL *u = url;
            dispatch_sync(dispatch_get_main_queue(), ^{ ok = [[NSWorkspace sharedWorkspace] openURL:u]; });
        }
        rt_log("[shell32] ShellExecuteW(%s): %s", file, ok ? "opened" : "failed");
        if (!ok) r = url ? 31 : 2;
    }
    free(op); free(file); free(params);
    return r;
}
