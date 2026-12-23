/* Test of the installer app of a release (release/first_run.m), a part of make test: Quit during the build stops the
 * installer and all its programs, and removes the part build, as Cancel does.
 *
 * The test runs the build window code of first_run.m in a child process, with a small script in place of install.sh, a
 * temporary home folder and no visible window. The script starts a second program and then writes no output, as a long
 * step of the real installer does. */
#define main first_run_main
#include "../release/first_run.m"
#undef main
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static NSString *test_resources(id self, SEL cmd) { (void)self; (void)cmd; return @(getenv("TEST_RESOURCES")); }
static void no_window(id self, SEL cmd, id sender) { (void)self; (void)cmd; (void)sender; }
static void no_activate(id self, SEL cmd) { (void)self; (void)cmd; }
static void replace(Class c, SEL s, IMP f) { class_replaceMethod(c, s, f, method_getTypeEncoding(class_getInstanceMethod(c, s))); }

/* The app during the build. action: "quit" or "cancel", as soon as the script runs. */
static int child(const char *action) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        [NSApp finishLaunching];
        replace([NSBundle class], @selector(resourcePath), (IMP)test_resources);
        replace([NSWindow class], @selector(makeKeyAndOrderFront:), (IMP)no_window);
        replace([NSApplication class], @selector(activate), (IMP)no_activate);
        Builder *b = [Builder new];
        [b buildWindow];
        NSString *started = [@(getenv("TEST_RESOURCES")) stringByAppendingPathComponent:@"started"];
        [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
          if (![NSFileManager.defaultManager fileExistsAtPath:started]) return;
          [t invalidate];
          if (!strcmp(action, "quit")) [NSApp terminate:nil];
          else [b cancel:nil];
        }];
        NSString *r = [b runWithGame:@"/nonexistent-game"];
        return r != nil && r.length == 0 ? 0 : 10;   /* the empty text: cancelled */
    }
}

static int write_script(NSString *path) {
    NSString *s = @"#!/bin/bash\n"
                  @"D=\"$TEST_RESOURCES\"\n"
                  @"sleep 60 &\n"
                  @"echo $$ $! > \"$D/pids\"\n"
                  @"head -c 100000 /dev/zero > \"$(dirname \"$0\")/part-build.bin\"\n"
                  @"touch \"$D/started\"\n"
                  @"sleep 60\n";
    return [s writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static int run(const char *self, const char *action) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"first_run_tests." stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSString *home = [dir stringByAppendingPathComponent:@"home"], *source = [dir stringByAppendingPathComponent:@"Source"];
    if (![fm createDirectoryAtPath:home withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![fm createDirectoryAtPath:source withIntermediateDirectories:YES attributes:nil error:nil] ||
        !write_script([source stringByAppendingPathComponent:@"install.sh"])) {
        printf("FAILED  installer app: %s: no temporary folder\n", action);
        return 1;
    }
    setenv("TEST_RESOURCES", dir.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", home.fileSystemRepresentation, 1);
    char *argv[] = {(char *)self, "child", (char *)action, NULL};
    pid_t pid = 0, script = 0, second = 0;
    int st = -1, failed = 0;
    if (posix_spawn(&pid, self, NULL, NULL, argv, environ) != 0) { printf("FAILED  installer app: %s: no child process\n", action); return 1; }
    for (int k = 0; k < 2000 && waitpid(pid, &st, WNOHANG) == 0; k++) usleep(10000);   /* 20 s at most */
    NSString *pids = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"pids"] encoding:NSUTF8StringEncoding error:nil];
    if (pids == nil || sscanf(pids.UTF8String, "%d %d", &script, &second) != 2) { printf("FAILED  installer app: %s: the installer did not start\n", action); failed = 1; }
    if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) { printf("FAILED  installer app: %s: the app did not end correctly (status 0x%x)\n", action, st); failed = 1; kill(pid, SIGKILL); }
    if (script > 0 && (kill(script, 0) == 0 || kill(second, 0) == 0)) { printf("FAILED  installer app: %s: the installer still runs\n", action); failed = 1; kill(-script, SIGKILL); }
    if ([fm fileExistsAtPath:[home stringByAppendingPathComponent:@"Library/Application Support/SingularityMac/Build"]]) {
        printf("FAILED  installer app: %s: the part build is still on the disk\n", action);
        failed = 1;
    }
    [fm removeItemAtPath:dir error:nil];
    if (!failed) printf("ok      installer app: %s during the build\n", action);
    return failed;
}

int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[1], "child")) return child(argv[2]);
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        int failed = run(argv[0], "quit");
        failed |= run(argv[0], "cancel");
        return failed;
    }
}
