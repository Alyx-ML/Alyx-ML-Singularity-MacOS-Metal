/* The Singularity app of a GitHub release. It contains no game code and no game files.
 *
 * At each start:
 *   1. If this Mac has the game app of this release (~/Library/Application Support/SingularityMac/App), open it. Its
 *      launcher window (runtime/launcher.m) opens, and Play starts the game.
 *   2. Else ask for the game folder of the player, then make the game app on this Mac with the source code in
 *      Contents/Resources/Source (install.sh: check the game files, translate the game code, build the app). Show the
 *      steps in a window, then open the game app as in 1.
 * The app writes no log. */
#import <Cocoa/Cocoa.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

extern char **environ;

#define DEFAULTS_GAME_DIR @"GameDirectory"
#define MAX_OUTPUT (64 * 1024) /* the last part of the installer output that an error message can show */

/* Wait for cond, with the events of the windows (Cancel) in the meantime. A block that changes cond calls wake(). */
static void wake(void) {
    NSEvent *e = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                   timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
    if (e != nil) [NSApp postEvent:e atStart:NO];
}
static void run_until(bool (^cond)(void)) {
    while (!cond()) {
        @autoreleasepool {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture inMode:NSDefaultRunLoopMode dequeue:YES];
            if (e != nil && e.type != NSEventTypeApplicationDefined) [NSApp sendEvent:e];
        }
    }
}

static NSString *data_root(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SingularityMac"];
}
static NSString *build_dir(void) { return [data_root() stringByAppendingPathComponent:@"Build"]; }
static NSString *app_dir(void) { return [data_root() stringByAppendingPathComponent:@"App"]; }
static NSString *game_app(void) { return [app_dir() stringByAppendingPathComponent:@"Singularity.app"]; }
static NSString *stamp_path(void) { return [app_dir() stringByAppendingPathComponent:@"release.txt"]; }

/* The release that made the game app: the version of this app and the commit of its source code (make release writes
   Contents/Resources/SourceRevision.txt). A release with other source code thus makes the game app again, also when
   its version is the same. nil: the app has no commit (it is not complete). */
static NSString *release_id(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *path = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"SourceRevision.txt"];
    NSString *rev = [[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil]
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (rev.length == 0) return nil;
    return [NSString stringWithFormat:@"%@ (%@) %@", info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"], rev];
}

static void alert(NSString *title, NSString *text) {
    NSAlert *a = [NSAlert new];
    a.alertStyle = NSAlertStyleCritical;
    a.messageText = title;
    a.informativeText = text;
    [NSApp activate];
    [a runModal];
}

static bool game_app_ready(void) {
    NSString *stamp = [NSString stringWithContentsOfFile:stamp_path() encoding:NSUTF8StringEncoding error:nil];
    BOOL isdir = NO;
    return [stamp isEqualToString:release_id()] &&
           [NSFileManager.defaultManager fileExistsAtPath:[game_app() stringByAppendingPathComponent:@"Contents/MacOS/Singularity"]] &&
           [NSFileManager.defaultManager fileExistsAtPath:game_app() isDirectory:&isdir] && isdir;
}

static void open_game_app(void) {
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    __block bool done = false;
    __block NSError *failure = nil;
    cfg.activates = YES;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:game_app() isDirectory:YES]
                                        configuration:cfg
                                    completionHandler:^(NSRunningApplication *app, NSError *error) {
                                      (void)app;
                                      dispatch_async(dispatch_get_main_queue(), ^{
                                        failure = error;
                                        done = true;
                                        wake();
                                      });
                                    }];
    run_until(^bool { return done; });
    if (failure != nil)
        alert(@"Singularity cannot open.",
              [NSString stringWithFormat:@"The game app in %@ does not open: %@", app_dir(), failure.localizedDescription]);
}

/* The game folder of the player: the folder of the last start, or a folder from the open panel. nil: cancelled. */
static NSString *choose_game_folder(void) {
    NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:DEFAULTS_GAME_DIR];
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseDirectories = YES;
    p.canChooseFiles = NO;
    p.allowsMultipleSelection = NO;
    p.prompt = @"Choose";
    p.message = @"Choose your installed Singularity game folder (the GOG release: the folder that holds Binaries and "
                @"RvGame). Singularity is then made for this Mac from your copy. This takes some minutes, one time only.";
    if (last != nil) p.directoryURL = [NSURL fileURLWithPath:last isDirectory:YES];
    [NSApp activate];
    if ([p runModal] != NSModalResponseOK || p.URL.path == nil) return nil;
    return p.URL.path;
}

/* ---------------------------------------------------------------- the build window */

@interface Builder : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic) NSWindow *window;
@property(nonatomic) NSTextField *step;
@property(nonatomic) NSProgressIndicator *spinner;
@property(nonatomic) pid_t pid;   /* the installer and its process group; 0: it does not run */
@property(nonatomic) int status;
@property(nonatomic) NSMutableString *output;
@property(nonatomic) NSMutableData *pending;
@property(nonatomic) BOOL finished, cancelled;
@end

@implementation Builder

- (void)buildWindow {
    NSTextField *title = [NSTextField labelWithString:@"Making Singularity for this Mac"];
    NSTextField *note = [NSTextField labelWithString:@"Singularity is translated from your copy of the game. This takes "
                                                     @"some minutes and happens only once."];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    NSStackView *stack;
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    note.font = [NSFont systemFontOfSize:12];
    note.textColor = NSColor.secondaryLabelColor;
    note.lineBreakMode = NSLineBreakByWordWrapping;
    note.preferredMaxLayoutWidth = 420;
    self.step = [NSTextField labelWithString:@"Starting"];
    self.step.font = [NSFont systemFontOfSize:12];
    self.step.lineBreakMode = NSLineBreakByTruncatingTail;
    self.spinner = [NSProgressIndicator new];
    self.spinner.style = NSProgressIndicatorStyleBar;
    self.spinner.indeterminate = YES;
    [self.spinner startAnimation:nil];
    stack = [NSStackView stackViewWithViews:@[ title, note, self.spinner, self.step, cancel ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    stack.edgeInsets = NSEdgeInsetsMake(20, 20, 20, 20);
    [self.spinner.widthAnchor constraintEqualToConstant:420].active = YES;
    [self.step.widthAnchor constraintEqualToConstant:420].active = YES;
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 180)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"Singularity";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    self.window.contentView = stack;
    [self.window setContentSize:stack.fittingSize];
    [self.window center];
    NSApp.delegate = self;
    [NSApp activate];
    [self.window makeKeyAndOrderFront:nil];
}

/* One line of the installer output: a line "==> text" is the next step. */
- (void)line:(NSString *)l {
    if ([l hasPrefix:@"==> "]) self.step.stringValue = [l substringFromIndex:4];
    [self.output appendString:l];
    [self.output appendString:@"\n"];
    if (self.output.length > MAX_OUTPUT) [self.output deleteCharactersInRange:NSMakeRange(0, self.output.length - MAX_OUTPUT)];
}

- (void)data:(NSData *)d {
    const char *b;
    NSUInteger start = 0;
    [self.pending appendData:d];
    b = self.pending.bytes;
    for (NSUInteger k = 0; k < self.pending.length; k++) {
        if (b[k] != '\n') continue;
        NSString *l = [[NSString alloc] initWithBytes:b + start length:k - start encoding:NSUTF8StringEncoding];
        [self line:l != nil ? l : @""];
        start = k + 1;
    }
    [self.pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
}

/* The reason of a failed install: the last "Error:" line of the installer and the lines after it. */
- (NSString *)failure {
    NSRange r = [self.output rangeOfString:@"\nError: " options:NSBackwardsSearch];
    NSString *s = r.location != NSNotFound ? [self.output substringFromIndex:r.location + 1] : self.output;
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (s.length > 2000) s = [s substringFromIndex:s.length - 2000];
    return s.length > 0 ? s : @"The installer stopped with no message.";
}

- (void)cancel:(id)sender {
    (void)sender;
    self.cancelled = YES;
    if (self.pid > 0 && !self.finished) kill(-self.pid, SIGTERM);   /* the installer and its make, clang, python */
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self cancel:nil];
    return NO;
}

/* Quit (the Dock, or a logout) during the build: the same as Cancel. The app ends when this method returns, so it waits
   here until the installer and all its programs have stopped, and then removes the part build. */
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
    (void)app;
    if (self.pid <= 0) return NSTerminateNow;
    [self cancel:nil];
    for (int ms = 0; ms < 10000 && kill(-self.pid, 0) == 0; ms += 10) {
        if (ms == 5000) kill(-self.pid, SIGKILL);   /* a program that did not stop at SIGTERM */
        usleep(10000);
    }
    [NSFileManager.defaultManager removeItemAtPath:build_dir() error:nil];
    return NSTerminateNow;
}

/* Copy the source code to a folder that the build can write, run install.sh with the game folder, and wait. The
   result is nil on success, else the reason. */
- (NSString *)runWithGame:(NSString *)game {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *src = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Source"];
    NSString *work = build_dir();
    NSError *err = nil;
    self.output = [NSMutableString new];
    self.pending = [NSMutableData new];
    if (![fm fileExistsAtPath:[src stringByAppendingPathComponent:@"install.sh"]])
        return @"This app has no source code (Contents/Resources/Source/install.sh). Download the release again.";
    if (![fm createDirectoryAtPath:data_root() withIntermediateDirectories:YES attributes:nil error:&err])
        return [NSString stringWithFormat:@"The folder %@ cannot be made: %@", data_root(), err.localizedDescription];
    if ([fm fileExistsAtPath:work] && ![fm removeItemAtPath:work error:&err])
        return [NSString stringWithFormat:@"The old build folder %@ cannot be removed: %@", work, err.localizedDescription];
    if (![fm copyItemAtPath:src toPath:work error:&err])
        return [NSString stringWithFormat:@"The source code cannot be copied to %@: %@", work, err.localizedDescription];
    if (![fm createDirectoryAtPath:app_dir() withIntermediateDirectories:YES attributes:nil error:&err])
        return [NSString stringWithFormat:@"The folder %@ cannot be made: %@", app_dir(), err.localizedDescription];
    [fm removeItemAtPath:stamp_path() error:nil];
    const char *argv[] = {"/bin/bash", [work stringByAppendingPathComponent:@"install.sh"].fileSystemRepresentation, "--dest",
                          app_dir().fileSystemRepresentation, game.fileSystemRepresentation, NULL};
    int fds[2], rc;
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t at;
    pid_t pid = 0;
    if (pipe(fds) != 0) return [NSString stringWithFormat:@"The installer cannot start: pipe: %s", strerror(errno)];
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
    posix_spawn_file_actions_adddup2(&fa, fds[1], 2);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_addclose(&fa, fds[1]);
    posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_SETPGROUP);   /* a group of its own: Cancel stops the whole group */
    posix_spawnattr_setpgroup(&at, 0);
    rc = posix_spawn(&pid, "/bin/bash", &fa, &at, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    close(fds[1]);
    if (rc != 0) {
        close(fds[0]);
        return [NSString stringWithFormat:@"The installer cannot start: %s", strerror(rc)];
    }
    self.pid = pid;
    __block bool eof = false;
    int rfd = fds[0];
    dispatch_source_t rd = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)rfd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(rd, ^{
      char buf[65536];
      ssize_t got = read(rfd, buf, sizeof buf);
      if (got > 0) [self data:[NSData dataWithBytes:buf length:(NSUInteger)got]];
      else if (got == 0 || (errno != EINTR && errno != EAGAIN)) {
          eof = true;
          dispatch_source_cancel(rd);
          wake();
      }
    });
    dispatch_source_set_cancel_handler(rd, ^{
      close(rfd);
    });
    dispatch_resume(rd);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      int st = 0;
      while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        self.status = st;
        self.finished = YES;
        wake();
      });
    });
    run_until(^bool { return self.finished && eof; });
    self.pid = 0;
    if (self.pending.length > 0) {
        NSString *l = [[NSString alloc] initWithData:self.pending encoding:NSUTF8StringEncoding];
        [self line:l != nil ? l : @""];
    }
    int st = self.status;
    if (self.cancelled || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
        /* the build folder holds the translated game code of a part build (some GB) */
        [fm removeItemAtPath:work error:nil];
        return self.cancelled ? @"" : [self failure];
    }
    if (![fm fileExistsAtPath:[game_app() stringByAppendingPathComponent:@"Contents/MacOS/Singularity"]])
        return [NSString stringWithFormat:@"The installer finished, but %@ is missing.", game_app()];
    if (![release_id() writeToFile:stamp_path() atomically:YES encoding:NSUTF8StringEncoding error:&err])
        return [NSString stringWithFormat:@"%@ cannot be written: %@", stamp_path(), err.localizedDescription];
    /* The build folder holds the translated game code (some GB); the game app has all that it needs. */
    [fm removeItemAtPath:work error:nil];
    return nil;
}
@end

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];
        if (release_id() == nil) {
            alert(@"Singularity cannot open.",
                  @"This app is not complete: Contents/Resources/SourceRevision.txt is missing or empty. Download the "
                  @"release again.");
            return 1;
        }
        if (!game_app_ready()) {
            NSString *game = choose_game_folder();
            if (game == nil) return 0;
            [NSUserDefaults.standardUserDefaults setObject:game forKey:DEFAULTS_GAME_DIR];
            Builder *b = [Builder new];
            [b buildWindow];
            NSString *problem = [b runWithGame:game];
            [b.window orderOut:nil];
            if (problem != nil) {
                if (problem.length > 0) alert(@"Singularity could not be made for this Mac.", problem);
                return 1;
            }
        }
        open_game_app();
        return 0;
    }
}
