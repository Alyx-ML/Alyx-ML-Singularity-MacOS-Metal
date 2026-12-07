/* Program entry: finds the game folder (the launcher window, launcher.m), sets up guest memory and the modules, then
 * runs the game's entry point on a host thread of its own. The host main thread runs the AppKit event loop: window
 * and event work must run there, and it must stay free while guest threads wait for it (cocoa.m). */
#import <Cocoa/Cocoa.h>
#include "rt.h"
#include "cocoa.h"
#include "launcher.h"
#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

void rt_install_fault_handlers(void);
void rt_set_command_line(int argc, char **argv);
void rt_process_exit(uint32_t code) __attribute__((noreturn));
void sing_enh_init(void);
int sing_enh_skip_intro(void);
const char *rt_data_root(void);

bool rt_headless;
void cocoa_app_start(void);

static char game[1024];

/* the guest's main thread: loads the modules and runs the executable's entry point */
static void *guest_main(void *arg) {
    (void)arg;
    rt_thread_create_main(0x300000);
    rt_load_modules(game);
    const GModule *exe = rt_module_by_name("Singularity.exe");
    if (!exe) rt_fatal("the game executable is not part of this build");
    rt_log("starting the game at 0x%08x", exe->entry);
    uint32_t code = rt_invoke(rt_cpu(), exe->entry, 0, NULL);
    rt_process_exit(code);
}

/* The files of the GOG release that the port reads, with their SHA-256 values. The runtime checks the modules again
 * when it maps them (loader.c); this list gives the launcher window a clear message before the game starts. */
static const struct {
    const char *path, *sha256;
} game_files[] = {
    {"Binaries/Singularity.exe", "8d438b6c0bd51ab8f24a6a2b6ac569ded6def84b20dc407357c4f78e97c0be1e"},
    {"Binaries/binkw32.dll", "2ea39b01c3240f771f41750cf9e0f20ed2c4d1a68012f5f4edf9f51f5fa1376b"},
    {"Binaries/ogg.dll", "9d7cde353868e768e2630d6c01a51864283c406bafec6668a775dcac5743a586"},
    {"Binaries/vorbis.dll", "9946930fd3f2b080cd2fc11f03af02cafc4c1746abac78cd8bde8f187093fc67"},
    {"Binaries/vorbisfile.dll", "2d0c4a54b5e269375ad8797cff557536d1f778481ab2ffcc3d398d3cf01568b1"},
    {"Binaries/PhysXExtensions.dll", "f501412f6185338c3faf572f52b6aaf6fce15ffb3495ed9609129649bf2b249f"},
    {"Binaries/NxCooking.dll", "f207386e2b3fee396775b5d3055f0e72ba5506e63c7ccd2153ec8a3e0d22ea32"},
    {"RvGame/CookedPC/UI_SinglePlayer_SF.xxx", "c8cdb2e193b53781d7634eee88f2dc90fd168b5dcc639098441a2b489386984f"},
};
#define NGAME_FILES (sizeof game_files / sizeof game_files[0])

/* NSUserDefaults key: the game folder of the last Play */
#define DEFAULTS_GAME_DIR @"GameDirectory"

static NSString *nsstr(const char *s) {
    NSString *r = [NSString stringWithUTF8String:s];
    return r != nil ? r : @"(a name that is not UTF-8)";
}

static bool join(char *out, size_t n, const char *dir, const char *name) {
    int r = snprintf(out, n, "%s/%s", dir, name);
    return r > 0 && (size_t)r < n;
}

static bool is_file(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

/* The SHA-256 value of a file as 64 hex digits. On an error, err has the reason and the result is false. */
static bool sha256_file(const char *path, char out[65], char *err, size_t errn) {
    unsigned char md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX ctx;
    size_t got;
    int bad;
    FILE *f = fopen(path, "rb");
    if (!f) {
        snprintf(err, errn, "cannot open %s: %s", path, strerror(errno));
        return false;
    }
    unsigned char *buf = malloc(1u << 20);
    if (!buf) {
        fclose(f);
        snprintf(err, errn, "out of memory");
        return false;
    }
    CC_SHA256_Init(&ctx);
    while ((got = fread(buf, 1, 1u << 20, f)) > 0) CC_SHA256_Update(&ctx, buf, (CC_LONG)got);
    bad = ferror(f);
    fclose(f);
    free(buf);
    if (bad) {
        snprintf(err, errn, "the read of %s failed", path);
        return false;
    }
    CC_SHA256_Final(md, &ctx);
    for (int k = 0; k < CC_SHA256_DIGEST_LENGTH; k++) snprintf(out + 2 * k, 3, "%02x", md[k]);
    return true;
}

/* Does dir hold all game files? If not, *why tells the player what is wrong (the Binaries folder, a parent folder,
 * an installer, or no game files). */
static bool check_dir(const char *dir, NSString **why) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *d = nsstr(dir);
    bool all = true;
    for (size_t i = 0; i < NGAME_FILES; i++) {
        char p[1024];
        if (!join(p, sizeof p, dir, game_files[i].path) || !is_file(p)) all = false;
    }
    if (all) return true;
    if ([fm fileExistsAtPath:[d stringByAppendingPathComponent:@"Singularity.exe"]] &&
        [d.lastPathComponent caseInsensitiveCompare:@"Binaries"] == NSOrderedSame) {
        *why = [NSString stringWithFormat:@"This is the Binaries folder of the game. Select the folder above it, \"%@\".",
                                          d.stringByDeletingLastPathComponent];
        return false;
    }
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:d error:nil];
    for (NSString *n in names) {
        NSString *sub = [d stringByAppendingPathComponent:n];
        BOOL isdir = NO;
        if ([fm fileExistsAtPath:sub isDirectory:&isdir] && isdir &&
            [fm fileExistsAtPath:[sub stringByAppendingPathComponent:@"Binaries/Singularity.exe"]]) {
            *why = [NSString stringWithFormat:@"The game files are in the folder \"%@\". Select that folder.", sub];
            return false;
        }
    }
    for (NSString *n in names) {
        NSString *l = n.lowercaseString;
        if (([l hasPrefix:@"setup_"] && [l hasSuffix:@".exe"]) || [l hasSuffix:@".bin"]) {
            *why = [NSString stringWithFormat:@"The folder \"%@\" holds an installer, not the installed game. Install "
                                              @"Singularity, then copy the installed game folder (the folder that "
                                              @"holds Binaries and RvGame) to this Mac.",
                                              d];
            return false;
        }
    }
    *why = [NSString stringWithFormat:@"The folder \"%@\" does not hold the game files (Binaries/Singularity.exe and "
                                      @"RvGame). Select the installed game folder of the GOG release of Singularity.",
                                      d];
    return false;
}

/* The check of the launcher window: the problem of dir for the player, or nil if the game can start from dir. */
static NSString *dir_problem(const char *dir) {
    NSString *why = nil;
    if (!check_dir(dir, &why)) return why;
    for (size_t i = 0; i < NGAME_FILES; i++) {
        char path[1024], sum[65], err[1100];
        if (!join(path, sizeof path, dir, game_files[i].path)) return @"The game folder path is too long.";
        if (!sha256_file(path, sum, err, sizeof err)) return [NSString stringWithFormat:@"A game file cannot be read: %s.", err];
        if (strcmp(sum, game_files[i].sha256) != 0)
            return [NSString stringWithFormat:@"%s is not the supported version. This port supports only the GOG release "
                                              @"of Singularity. The file has the SHA-256 value %s; the supported file "
                                              @"has %s.",
                                              game_files[i].path, sum, game_files[i].sha256];
    }
    /* The NVIDIA system files that the installer put on this Mac (loader.c). They are not in the game folder. */
    NSString *again = @"Make the game app again: delete the folder ~/Library/Application Support/SingularityMac/App, "
                      @"then open the Singularity app that you downloaded (or run install.sh again).";
    for (size_t i = 0;; i++) {
        char path[1200], sum[65], err[1400];
        const char *name, *want;
        if (!rt_system_file(i, path, sizeof path, &name, &want)) break;
        if (!is_file(path))
            return [NSString stringWithFormat:@"The NVIDIA system file %s is missing (%s). The installer puts it there. %@",
                                              name, path, again];
        if (!sha256_file(path, sum, err, sizeof err))
            return [NSString stringWithFormat:@"An NVIDIA system file cannot be read: %s. %@", err, again];
        if (strcmp(sum, want) != 0)
            return [NSString stringWithFormat:@"The NVIDIA system file %s is not the file that this build needs: it has "
                                              @"the SHA-256 value %s, and the build needs %s. %@",
                                              path, sum, want, again];
    }
    return nil;
}

/* The real path of the Binaries folder in out: dir itself (is_binaries) or dir/Binaries. False if that folder has no
 * Singularity.exe. */
static bool binaries_of(const char *dir, bool is_binaries, char *out, size_t n) {
    char path[1024], real[PATH_MAX], exe[PATH_MAX + 32];
    if (is_binaries ? snprintf(path, sizeof path, "%s", dir) >= (int)sizeof path : !join(path, sizeof path, dir, "Binaries"))
        return false;
    if (!realpath(path, real)) return false;
    snprintf(exe, sizeof exe, "%s/Singularity.exe", real);
    if (!is_file(exe) || strlen(real) >= n) return false;
    memcpy(out, real, strlen(real) + 1);
    return true;
}

/* The game folder, in this order:
 *   1. SING_GAME_DIR: the Binaries folder of the game (development and test runs; no window).
 *   2. A headless run (SING_HEADLESS=1): the game folder of the build (SING_BUILD_GAME_DIR, Makefile GAME), else
 *      ~/Library/Application Support/SingularityMac/Game.
 *   3. The launcher window (launcher.m). It shows first the folder of the last Play, else the folder of the build.
 * The result is 1 with the Binaries folder in out, 0 when the player closed the launcher window, -1 when no game
 * folder was found. */
static int find_game_dir(char *out, size_t n) {
    const char *env = getenv("SING_GAME_DIR");
#ifdef SING_BUILD_GAME_DIR
    const char *built = SING_BUILD_GAME_DIR;
#else
    const char *built = NULL;
#endif
    if (env) return binaries_of(env, true, out, n) ? 1 : -1;
    if (rt_headless) {
        char def[1024];
        const char *home = getenv("HOME");
        if (built && binaries_of(built, false, out, n)) return 1;
        snprintf(def, sizeof def, "%s/Library/Application Support/SingularityMac/Game", home ? home : "");
        return binaries_of(def, false, out, n) ? 1 : -1;
    }
    char settings[1200], root[1024], initial[1024];
    const char *first = NULL;
    NSString *remembered = [NSUserDefaults.standardUserDefaults stringForKey:DEFAULTS_GAME_DIR];
    if (remembered.fileSystemRepresentation &&
        snprintf(initial, sizeof initial, "%s", remembered.fileSystemRepresentation) < (int)sizeof initial)
        first = initial;
    /* The folder of the last Play was moved or removed: show the folder of the build if it can be used. */
    if (built && (!first || dir_problem(first) != nil) && dir_problem(built) == nil) first = built;
    if (!join(settings, sizeof settings, rt_data_root(), "Enhancements.cfg")) rt_fatal("the settings path is too long");
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    if (!sing_launcher_run(settings, first, dir_problem, root, sizeof root)) return 0;
    [NSUserDefaults.standardUserDefaults setObject:nsstr(root) forKey:DEFAULTS_GAME_DIR];
    return binaries_of(root, false, out, n) ? 1 : -1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        /* The process that rt_fatal starts: show the message of the fatal error to the player, then end. This
         * process has no game. It is marked headless, so that an error here cannot start one more process. */
        if (argc == 3 && !strcmp(argv[1], RT_FATAL_ARG)) {
            rt_headless = true;
            cocoa_alert("Singularity stopped because of an error", argv[2], 1, 0, NULL);
            return 3;
        }
        rt_headless = getenv("SING_HEADLESS") && getenv("SING_HEADLESS")[0] == '1';
        rt_trace_imports = getenv("SING_TRACE") && getenv("SING_TRACE")[0] == '1';
        int found = find_game_dir(game, sizeof game);
        if (found == 0) return 0;   /* the launcher window was closed */
        if (found < 0) {
            const char *msg = "Singularity.exe was not found. Open the app and select the installed game folder (the "
                              "folder that contains Binaries and RvGame), or set SING_GAME_DIR to the Binaries folder "
                              "of the game.";
            rt_log("%s", msg);
            if (!rt_headless) cocoa_alert("The game files were not found", msg, 1, 0, NULL);
            return 2;
        }
        rt_mem_init();
        rt_install_fault_handlers();
        sing_enh_init();
        /* the setting "Skip Intro Videos" (sing_enh.c): the engine's switch -nostartupmovies */
        int skip = sing_enh_skip_intro();
        if (argc < 0 || argc > 4096) rt_fatal("bad argument count %d", argc);
        char **args = calloc((size_t)argc + 2, sizeof *args);
        if (!args) rt_fatal("out of memory");
        for (int k = 0; k < argc; k++) args[k] = argv[k];
        static char nostartup[] = "-nostartupmovies";
        if (skip) args[argc] = nostartup;
        rt_set_command_line(argc + (skip ? 1 : 0), args);
        free(args);
        rt_log("Singularity for macOS: game folder %s%s", game, rt_headless ? " (headless run: no windows, no audio)" : "");
        if (!rt_headless) cocoa_app_start();
        pthread_attr_t a;
        pthread_attr_init(&a);
        pthread_attr_setstacksize(&a, 64u << 20);   /* host stack for the translated frames of the main guest thread */
        pthread_t t;
        if (pthread_create(&t, &a, guest_main, NULL) != 0) rt_fatal("cannot start the main guest thread");
        pthread_attr_destroy(&a);
        if (rt_headless) { pthread_join(t, NULL); return 0; }
        [NSApp run];
        return 0;
    }
}
