/* The launcher window of the app. See launcher.h.
 *
 * The layout, the colors and the controls are those of the launcher of the Prototype Mac port: a dark window with the
 * title in DIN Condensed Bold (a font of macOS) and standard AppKit controls in the dark appearance:
 *   - left: the graphics and the HDR settings,
 *   - right, top: the game folder and the game settings,
 *   - right, bottom: Restore Defaults and Play (Return).
 * The header shows the art of the game: the icon of the GOG release and the logo of the splash image of the game.
 * The repository holds no game art: make app copies both from the game folder into the app (Makefile).
 *
 * The settings file has the format of runtime/sing_enh.c: one line "<key>=<value>" for each setting of
 * runtime/sing_settings.h, and comment lines that start with "#". A file that does not exist gives the default
 * values. A file with an error is not changed until the player selects Play; the window tells the player about the
 * error. */
#import <Cocoa/Cocoa.h>

#include "launcher.h"
#include "sing_settings.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define LAUNCHER_PATH_LEN 1024
#define MAX_VALUES 16

/* ---------------------------------------------------------------- settings */

#define SING_ID(name, lo, hi, step, def) S_##name,
typedef enum { SING_SETTINGS(SING_ID) S_COUNT } setting_id;
#undef SING_ID

typedef struct setting_def {
    const char *key;
    int lo, hi, step, def;
} setting_def;

#define SING_DEF(name, lo, hi, step, def) {#name, lo, hi, step, def},
static const setting_def defs[S_COUNT] = {SING_SETTINGS(SING_DEF)};
#undef SING_DEF

static const int peak_nits[RT_ENH_HDR_PEAKS] = RT_ENH_HDR_PEAK_NITS;
static const int paper_nits[RT_ENH_HDR_PAPERS] = RT_ENH_HDR_PAPER_NITS;

typedef enum { NAMES, DEGREES, NITS, PAPER_NITS } value_kind;

/* The text of a setting in the window. */
typedef struct setting_text {
    setting_id id;
    const char *label;
    const char *hint;
    value_kind kind;
    const char *names[MAX_VALUES]; /* NAMES: one name for each value lo, lo + step, ... hi */
} setting_text;

static const setting_text graphics_rows[] = {
    {S_aa, "Anti-Aliasing", "MetalFX or MTSR smooths jagged edges. Quality, Balanced and Performance render fewer pixels and upscale.",
     NAMES, {"Off", "MetalFX", "MetalFX Quality", "MetalFX Balanced", "MetalFX Performance",
             "MTSR", "MTSR Quality", "MTSR Balanced", "MTSR Performance"}},
    {S_sharpen, "Sharpening", "Sharpens the MetalFX or MTSR image.", NAMES, {"Off", "Low", "Medium", "High"}},
    {S_fg, "Frame Generation", "MetalFX makes one more frame between two frames. It needs macOS 27.", NAMES, {"Off", "On"}},
    {S_ao, "Ambient Occlusion", "Darker corners and contact areas. Ray Traced uses the scene geometry.", NAMES,
     {"Off", "Low", "Medium", "High", "Ray Traced"}},
    {S_gi, "Global Illumination", "Light that bounces off lit surfaces onto surfaces near them. Ray Traced needs an M3 or later.",
     NAMES, {"Off", "Low", "Medium", "High", "Ray Traced"}},
    {S_ssr, "Reflections", "Surfaces reflect the scene, most at low viewing angles.", NAMES,
     {"Off", "Low", "Medium", "High", "Ray Traced"}},
    {S_contact, "Contact Shadows", "Small shadows at feet. Ray Traced also gives moving lights sharp shadows. It needs an M3 or later.",
     NAMES, {"Off", "On", "Ray Traced"}},
    {S_bloom, "Bloom", "A soft glow around bright lights.", NAMES, {"Off", "Low", "Medium", "High"}},
    {S_tonemap, "Tone Mapping", "GT7 gives softer highlights and truer colors.", NAMES, {"Game", "GT7"}},
    {S_fov, "Field of View", "Shows more of the scene around the camera.", DEGREES, {0}},
    {S_fps, "Frame Rate Limit", "Frames at even intervals, in step with the refreshes of the display.",
     NAMES, {"Off", "30", "40", "60", "120"}},
};

static const setting_text hdr_rows[] = {
    {S_hdr, "HDR Output", "Brighter highlights on an HDR display.", NAMES, {"Off", "On"}},
    {S_peak, "Peak Brightness", "Automatic uses all the brightness that macOS gives. Else set it to the peak brightness of your display.", NITS, {0}},
    {S_paper, "Paper White", "The brightness of white in the game and its menus.", PAPER_NITS, {0}},
};

static const setting_text game_rows[] = {
    {S_intro, "Skip Intro Videos", "The game starts at the main menu.", NAMES, {"Off", "On"}},
};

#define NGRAPHICS (sizeof graphics_rows / sizeof graphics_rows[0])
#define NHDR (sizeof hdr_rows / sizeof hdr_rows[0])
#define NGAME (sizeof game_rows / sizeof game_rows[0])
_Static_assert(NGRAPHICS + NHDR + NGAME == S_COUNT, "each setting needs one row in the launcher window");

static int value_count(setting_id id) { return (defs[id].hi - defs[id].lo) / defs[id].step + 1; }
static int value_at(setting_id id, int index) { return defs[id].lo + index * defs[id].step; }
static bool valid_value(setting_id id, int v) {
    if (id == S_gi && v == 4 && !d3d9_enh_hw_raytracing()) return false;   /* ray traced: hardware ray tracing only */
    if (id == S_contact && v == 2 && !d3d9_enh_hw_raytracing()) return false;
    return v >= defs[id].lo && v <= defs[id].hi && (v - defs[id].lo) % defs[id].step == 0;
}

/* ---------------------------------------------------------------- palette */

static NSColor *rgb(unsigned hex) {
    return [NSColor colorWithSRGBRed:(CGFloat)((hex >> 16) & 0xFFu) / 255.0
                               green:(CGFloat)((hex >> 8) & 0xFFu) / 255.0
                                blue:(CGFloat)(hex & 0xFFu) / 255.0
                               alpha:1.0];
}

#define C_GROUND 0x060508u   /* window */
#define C_PANEL 0x0F0E12u    /* setting groups */
#define C_TEXT 0xEFEBE5u     /* labels (16:1 on the panel) */
#define C_HINT 0x9A948Cu     /* hints (6.4:1 on the panel) */
#define C_RED 0xC4142Bu      /* the rule and the Play button (white text 6:1) */
#define C_RED_TEXT 0xE8344Au /* group titles (4.9:1 on the window) */
#define C_OK 0x6CC08Bu
#define C_WARN 0xE8A93Eu

/* ---------------------------------------------------------------- errors */

static _Noreturn void launcher_fail(NSString *title, NSString *text) {
    NSAlert *a = [NSAlert new];
#if SING_LOGGING
    fprintf(stderr, "Singularity: %s %s\n", title.UTF8String, text.UTF8String);
#endif
    a.alertStyle = NSAlertStyleCritical;
    a.messageText = title;
    a.informativeText = text;
    [a runModal];
    exit(1);
}

static NSString *nsstr(const char *s) {
    NSString *r = [NSString stringWithUTF8String:s];
    return r != nil ? r : @"(a name that is not UTF-8)";
}

/* ---------------------------------------------------------------- game art */

#define ART_MAX_SIDE 8192 /* the largest width or height of the splash image */
#define LOGO_LEVEL 6      /* a pixel with a red, green or blue value above this is part of the logo or its glow */
#define LOGO_MARGIN 6     /* black pixels around the glow */

/* An image of the app bundle (make app puts it in Contents/Resources). */
static NSImage *bundle_image(NSString *name, NSString *type) {
    NSString *path = [NSBundle.mainBundle pathForResource:name ofType:type];
    NSImage *img = path != nil ? [[NSImage alloc] initWithContentsOfFile:path] : nil;
    if (img == nil)
        launcher_fail(@"The app has no game art.",
                      [NSString stringWithFormat:@"Contents/Resources/%@.%@ is missing or damaged. Build the app again "
                                                 @"with make app.", name, type]);
    return img;
}

/* The logo of the splash image of the game: the part of the image with the bright pixels and their glow. The splash
   image is the logo on black; the screen blend puts it on the color of the window, so no black box shows. */
static NSImage *splash_logo(void) {
    NSImage *splash = bundle_image(@"Splash", @"bmp");
    NSRect r = NSZeroRect;
    CGImageRef img = [splash CGImageForProposedRect:&r context:nil hints:nil], part;
    CGColorSpaceRef cs;
    CGContextRef ctx;
    const uint8_t *px;
    size_t w, h, x0, y0, x1 = 0, y1 = 0, cw, ch;
    NSColor *ground = rgb(C_GROUND);
    NSImage *logo;
    if (img == NULL) launcher_fail(@"The app has no game art.", @"Contents/Resources/Splash.bmp cannot be decoded.");
    w = CGImageGetWidth(img);
    h = CGImageGetHeight(img);
    if (w == 0 || h == 0 || w > ART_MAX_SIDE || h > ART_MAX_SIDE)
        launcher_fail(@"The app has no game art.", @"Contents/Resources/Splash.bmp has a size that is not valid.");
    cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs == NULL) launcher_fail(@"The game art cannot be shown.", @"The sRGB color space cannot be made.");
    /* Read the pixels in RGBA order (w, h <= ART_MAX_SIDE, so w * 4 * h does not overflow). */
    ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    if (ctx == NULL) {
        CGColorSpaceRelease(cs);
        launcher_fail(@"The game art cannot be shown.", @"The memory for the splash image cannot be allocated.");
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), img);
    px = CGBitmapContextGetData(ctx);
    x0 = w;
    y0 = h;
    for (size_t y = 0; y < h; y++) /* row 0 of the data is the top row of the image */
        for (size_t x = 0; x < w; x++) {
            const uint8_t *p = px + (y * w + x) * 4;
            if (p[0] <= LOGO_LEVEL && p[1] <= LOGO_LEVEL && p[2] <= LOGO_LEVEL) continue;
            if (x < x0) x0 = x;
            if (y < y0) y0 = y;
            if (x + 1 > x1) x1 = x + 1;
            if (y + 1 > y1) y1 = y + 1;
        }
    CGContextRelease(ctx);
    if (x0 >= x1 || y0 >= y1) {
        CGColorSpaceRelease(cs);
        launcher_fail(@"The game art cannot be shown.", @"The splash image has no logo (it is black).");
    }
    x0 = x0 > LOGO_MARGIN ? x0 - LOGO_MARGIN : 0;
    y0 = y0 > LOGO_MARGIN ? y0 - LOGO_MARGIN : 0;
    x1 = w - x1 > LOGO_MARGIN ? x1 + LOGO_MARGIN : w;
    y1 = h - y1 > LOGO_MARGIN ? y1 + LOGO_MARGIN : h;
    cw = x1 - x0;
    ch = y1 - y0;
    part = CGImageCreateWithImageInRect(img, CGRectMake((CGFloat)x0, (CGFloat)y0, (CGFloat)cw, (CGFloat)ch));
    ctx = part != NULL ? CGBitmapContextCreate(NULL, cw, ch, 8, cw * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast) : NULL;
    CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        CGImageRelease(part);
        launcher_fail(@"The game art cannot be shown.", @"The memory for the logo cannot be allocated.");
    }
    CGContextSetFillColorWithColor(ctx, ground.CGColor);
    CGContextFillRect(ctx, CGRectMake(0, 0, (CGFloat)cw, (CGFloat)ch));
    CGContextSetBlendMode(ctx, kCGBlendModeScreen);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)cw, (CGFloat)ch), part);
    CGImageRelease(part);
    part = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (part == NULL) launcher_fail(@"The game art cannot be shown.", @"The image of the logo cannot be made.");
    logo = [[NSImage alloc] initWithCGImage:part size:NSMakeSize((CGFloat)cw, (CGFloat)ch)];
    CGImageRelease(part);
    return logo;
}

/* ---------------------------------------------------------------- settings file */

/* Read the settings file into values (the defaults first). Returns nil, or the problem of the file. */
static NSString *read_settings(const char *path, int values[S_COUNT]) {
    char line[256];
    unsigned num = 0;
    FILE *f;
    for (int i = 0; i < S_COUNT; i++) values[i] = defs[i].def;
    f = fopen(path, "r");
    if (f == NULL) {
        if (errno == ENOENT) return nil;
        return [NSString stringWithFormat:@"The settings file cannot be read (%s).", strerror(errno)];
    }
    while (fgets(line, sizeof line, f) != NULL) {
        size_t len = strcspn(line, "\r\n");
        char *eq, *end = NULL;
        long v;
        int k;
        num++;
        if (line[len] == 0 && !feof(f)) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file is too long.", num];
        }
        line[len] = 0;
        if (line[0] == 0 || line[0] == '#') continue;
        eq = strchr(line, '=');
        if (eq == NULL) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file is not \"<setting>=<value>\".", num];
        }
        *eq = 0;
        for (k = 0; k < S_COUNT && strcmp(defs[k].key, line) != 0; k++) {}
        if (k == S_COUNT) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file has the unknown setting %s.", num, line];
        }
        errno = 0;
        v = strtol(eq + 1, &end, 10);
        if (k == S_gi && end != eq + 1 && *end == 0 && errno == 0 && v == 4 && !d3d9_enh_hw_raytracing()) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file: gi=4 (Ray Traced global illumination) needs a "
                                              @"Mac with hardware ray tracing (M3 or later).", num];
        }
        if (k == S_contact && end != eq + 1 && *end == 0 && errno == 0 && v == 2 && !d3d9_enh_hw_raytracing()) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file: contact=2 (Ray Traced contact shadows) needs a "
                                              @"Mac with hardware ray tracing (M3 or later).", num];
        }
        if (end == eq + 1 || *end != 0 || errno != 0 || v < defs[k].lo || v > defs[k].hi || !valid_value((setting_id)k, (int)v)) {
            fclose(f);
            return [NSString stringWithFormat:@"Line %u of the settings file: %s=%s is not a value of the setting.", num,
                                              line, eq + 1];
        }
        values[k] = (int)v;
    }
    if (ferror(f)) {
        int e = errno;
        fclose(f);
        return [NSString stringWithFormat:@"The settings file cannot be read (%s).", strerror(e)];
    }
    fclose(f);
    return nil;
}

/* Write the settings file (a temporary file, then a rename), in the format of save() in runtime/sing_enh.c. Returns
   nil, or the problem. */
static NSString *write_settings(const char *path, const int values[S_COUNT]) {
    char tmp[LAUNCHER_PATH_LEN + 8];
    NSString *dir = nsstr(path).stringByDeletingLastPathComponent;
    NSError *err = nil;
    FILE *f;
    int r = snprintf(tmp, sizeof tmp, "%s.tmp", path);
    if (r <= 0 || (size_t)r >= sizeof tmp) return @"The path of the settings file is too long.";
    if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err])
        return [NSString stringWithFormat:@"The folder %@ cannot be made: %@", dir, err.localizedDescription];
    f = fopen(tmp, "w");
    if (f == NULL) return [NSString stringWithFormat:@"The settings file cannot be written (%s).", strerror(errno)];
    bool ok = fprintf(f, "# Singularity for macOS: enhancement settings (the Enhancements page of the game changes them)\n") > 0;
    for (int i = 0; i < S_COUNT && ok; i++) ok = fprintf(f, "%s=%d\n", defs[i].key, values[i]) > 0;
    if (fclose(f) != 0) ok = false;
    if (!ok) {
        int e = errno;
        remove(tmp);
        return [NSString stringWithFormat:@"The settings file cannot be written (%s).", strerror(e)];
    }
    if (rename(tmp, path) != 0) {
        int e = errno;
        remove(tmp);
        return [NSString stringWithFormat:@"The settings file cannot be replaced (%s).", strerror(e)];
    }
    return nil;
}

/* ---------------------------------------------------------------- window */

@interface SingLauncher : NSObject <NSWindowDelegate>
@property(nonatomic) NSWindow *window;
@property(nonatomic) NSTextField *path;
@property(nonatomic) NSImageView *statusIcon;
@property(nonatomic) NSTextField *status;
@property(nonatomic) NSTextField *banner;
@property(nonatomic) NSButton *play;
@property(nonatomic) NSMutableDictionary<NSNumber *, NSPopUpButton *> *popups;
@property(nonatomic) BOOL finished;
@property(nonatomic) BOOL playChosen;
@end

@implementation SingLauncher {
@public
    char settingsPath[LAUNCHER_PATH_LEN];
    char dir[LAUNCHER_PATH_LEN];
    bool dirOK;
    sing_launcher_check_fn check;
}

static NSTextField *text_label(NSString *s, NSFont *font, unsigned color) {
    NSTextField *t = [NSTextField labelWithString:s];
    t.font = font;
    t.textColor = rgb(color);
    return t;
}

static NSTextField *group_title(NSString *s) {
    NSFont *f = [NSFont fontWithName:@"DINCondensed-Bold" size:17];
    NSTextField *t;
    if (f == nil) launcher_fail(@"A font of macOS is missing.", @"The font DIN Condensed Bold is not installed.");
    t = [NSTextField labelWithAttributedString:[[NSAttributedString alloc]
                                                   initWithString:s.uppercaseString
                                                       attributes:@{
                                                           NSFontAttributeName : f,
                                                           NSForegroundColorAttributeName : rgb(C_RED_TEXT),
                                                           NSKernAttributeName : @1.6,
                                                       }]];
    t.accessibilityRole = NSAccessibilityStaticTextRole;
    return t;
}

/* The name of the value index of a setting in its menu. */
static NSString *value_name(const setting_text *st, int index) {
    int v = value_at(st->id, index);
    switch (st->kind) {
    case NAMES:
        if (index >= MAX_VALUES || st->names[index] == NULL) launcher_fail(@"The launcher is damaged.", @"A setting value has no name.");
        return nsstr(st->names[index]);
    case DEGREES:
        return v == defs[st->id].def ? [NSString stringWithFormat:@"%d° (Game)", v] : [NSString stringWithFormat:@"%d°", v];
    case NITS:
        if (v < 0 || v >= RT_ENH_HDR_PEAKS) launcher_fail(@"The launcher is damaged.", @"A peak brightness has no value.");
        return peak_nits[v] ? [NSString stringWithFormat:@"%d nits", peak_nits[v]] : @"Automatic";
    case PAPER_NITS:
        if (v < 0 || v >= RT_ENH_HDR_PAPERS) launcher_fail(@"The launcher is damaged.", @"A paper white has no value.");
        return [NSString stringWithFormat:@"%d nits", paper_nits[v]];
    }
    launcher_fail(@"The launcher is damaged.", @"A setting has an unknown kind of value.");
}

#define PANEL_PAD 20 /* the left and right inset of a panel (panel()) */
#define MENU_WIDTH 118
#define GRID_GAP 16

/* A setting group for a panel of the given width: the title, then one row for each setting (the label and its hint
   at the left, the menu at the right). */
- (NSStackView *)groupWithTitle:(NSString *)title rows:(const setting_text *)rows count:(size_t)count panelWidth:(CGFloat)width {
    NSMutableArray<NSArray<NSView *> *> *cells = [NSMutableArray new];
    NSGridView *grid;
    NSStackView *stack;
    for (size_t i = 0; i < count; i++) {
        const setting_text *st = &rows[i];
        NSTextField *label = text_label(nsstr(st->label), [NSFont systemFontOfSize:13 weight:NSFontWeightMedium], C_TEXT);
        NSTextField *hint = text_label(nsstr(st->hint), [NSFont systemFontOfSize:11], C_HINT);
        NSStackView *texts = [NSStackView stackViewWithViews:@[ label, hint ]];
        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        int n = value_count(st->id);
        if ((st->id == S_gi || st->id == S_contact) && !d3d9_enh_hw_raytracing()) n--;   /* no Ray Traced value without hardware ray tracing */
        texts.orientation = NSUserInterfaceLayoutOrientationVertical;
        texts.alignment = NSLayoutAttributeLeading;
        texts.spacing = 1;
        hint.lineBreakMode = NSLineBreakByWordWrapping;
        hint.preferredMaxLayoutWidth = width - 2 * PANEL_PAD - MENU_WIDTH - GRID_GAP;
        if (n < 1 || (st->kind == NAMES && n > MAX_VALUES))
            launcher_fail(@"The launcher is damaged.", @"A setting has too many values.");
        for (int v = 0; v < n; v++) [pop addItemWithTitle:value_name(st, v)];
        pop.accessibilityLabel = nsstr(st->label);
        pop.toolTip = nsstr(st->hint);
        [pop.widthAnchor constraintEqualToConstant:MENU_WIDTH].active = YES;
        self.popups[@(st->id)] = pop;
        [cells addObject:@[ texts, pop ]];
    }
    grid = [NSGridView gridViewWithViews:cells];
    grid.rowSpacing = 12;
    grid.columnSpacing = GRID_GAP;
    [grid columnAtIndex:1].xPlacement = NSGridCellPlacementTrailing;
    grid.rowAlignment = NSGridRowAlignmentNone;
    for (size_t i = 0; i < count; i++) [grid rowAtIndex:(NSInteger)i].yPlacement = NSGridCellPlacementCenter;
    stack = [NSStackView stackViewWithViews:@[ group_title(title), grid ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 12;
    [grid.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return stack;
}

/* A panel hugs its content, and the content wants the smallest height that its views allow (a weak height-0
   constraint: weaker than the compression resistance of the views, 750, stronger than the hugging of the right
   column, 250). So the free space of the right column goes between the panels and the buttons, not into the rows of
   a panel. */
static NSView *panel(NSStackView *content, CGFloat width) {
    NSView *p = [NSView new];
    NSLayoutConstraint *hug, *shortest;
    p.wantsLayer = YES;
    p.layer.backgroundColor = [rgb(C_PANEL) colorWithAlphaComponent:0.84].CGColor;
    p.layer.cornerRadius = 12;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [p addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:p.leadingAnchor constant:PANEL_PAD],
        [content.trailingAnchor constraintEqualToAnchor:p.trailingAnchor constant:-PANEL_PAD],
        [content.topAnchor constraintEqualToAnchor:p.topAnchor constant:18],
        [content.bottomAnchor constraintLessThanOrEqualToAnchor:p.bottomAnchor constant:-20],
        [p.widthAnchor constraintEqualToConstant:width],
    ]];
    hug = [content.bottomAnchor constraintEqualToAnchor:p.bottomAnchor constant:-20];
    hug.priority = NSLayoutPriorityDefaultHigh;
    hug.active = YES;
    shortest = [content.heightAnchor constraintEqualToConstant:0];
    shortest.priority = 500;
    shortest.active = YES;
    return p;
}

- (NSStackView *)folderGroup {
    NSButton *choose = [NSButton buttonWithTitle:@"Choose Folder…" target:self action:@selector(choose:)];
    NSStackView *statusRow, *stack;
    self.path = text_label(@"", [NSFont systemFontOfSize:12], C_TEXT);
    self.path.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.path.selectable = YES;
    self.path.accessibilityLabel = @"Game folder";
    [self.path setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.statusIcon = [NSImageView new];
    [self.statusIcon.widthAnchor constraintEqualToConstant:16].active = YES;
    [self.statusIcon.heightAnchor constraintEqualToConstant:16].active = YES;
    self.status = text_label(@"", [NSFont systemFontOfSize:12], C_HINT);
    self.status.lineBreakMode = NSLineBreakByWordWrapping;
    self.status.preferredMaxLayoutWidth = 250;
    statusRow = [NSStackView stackViewWithViews:@[ self.statusIcon, self.status ]];
    statusRow.alignment = NSLayoutAttributeTop;
    statusRow.spacing = 8;
    stack = [NSStackView stackViewWithViews:@[ group_title(@"Game folder"), self.path, statusRow, choose ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    [stack setCustomSpacing:14 afterView:statusRow];
    [self.path.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    [statusRow.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return stack;
}

- (void)showFolder {
    NSString *problem;
    NSImage *img;
    unsigned color;
    if (dir[0] == 0) {
        self.path.stringValue = @"No folder selected";
        self.path.textColor = rgb(C_HINT);
        problem = @"Choose the installed game folder of the GOG release (the folder that holds Binaries and RvGame).";
        dirOK = false;
    } else {
        self.path.stringValue = [nsstr(dir) stringByAbbreviatingWithTildeInPath];
        self.path.textColor = rgb(C_TEXT);
        self.path.toolTip = nsstr(dir);
        problem = check(dir);
        dirOK = problem == nil;
    }
    color = dirOK ? C_OK : C_WARN;
    img = [NSImage imageWithSystemSymbolName:dirOK ? @"checkmark.circle.fill" : @"exclamationmark.triangle.fill"
                    accessibilityDescription:dirOK ? @"Ready" : @"Problem"];
    if (img == nil) launcher_fail(@"A symbol of macOS is missing.", @"The status symbol cannot be loaded.");
    self.statusIcon.image = img;
    self.statusIcon.contentTintColor = rgb(color);
    self.status.stringValue = dirOK ? @"The GOG release of Singularity. Ready to play." : problem;
    self.status.textColor = dirOK ? rgb(C_TEXT) : rgb(C_WARN);
    self.play.enabled = dirOK;
}

- (void)showValues:(const int *)values {
    for (int i = 0; i < S_COUNT; i++) {
        int index = (values[i] - defs[i].lo) / defs[i].step;
        [self.popups[@(i)] selectItemAtIndex:index];
    }
}

#define ICON_SIZE 64     /* the width and height of the icon in the header */
#define LOGO_HEIGHT 80   /* the height of the logo with its glow (the letters are about half of it) */

- (void)build {
    NSTextField *versionNote;
    NSImageView *icon, *logo;
    NSImage *logoImage;
    NSView *rule, *left, *right, *content;
    NSStackView *header, *columns, *leftStack, *rightStack, *buttons, *notes, *actions, *root;
    NSButton *restore;
    self.popups = [NSMutableDictionary new];

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 640)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"Singularity";
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.titlebarAppearsTransparent = YES;
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.backgroundColor = rgb(C_GROUND);
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;

    /* The header: the icon of the game, then its logo. */
    icon = [NSImageView imageViewWithImage:bundle_image(@"AppIcon", @"icns")];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    icon.accessibilityElement = NO;
    [icon.widthAnchor constraintEqualToConstant:ICON_SIZE].active = YES;
    [icon.heightAnchor constraintEqualToConstant:ICON_SIZE].active = YES;
    logoImage = splash_logo();
    logo = [NSImageView imageViewWithImage:logoImage];
    logo.imageScaling = NSImageScaleProportionallyUpOrDown;
    logo.accessibilityLabel = @"Singularity";
    [logo.heightAnchor constraintEqualToConstant:LOGO_HEIGHT].active = YES;
    [logo.widthAnchor constraintEqualToConstant:LOGO_HEIGHT * logoImage.size.width / logoImage.size.height].active = YES;
    header = [NSStackView stackViewWithViews:@[ icon, logo ]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 12;

    rule = [NSView new];
    rule.wantsLayer = YES;
    rule.layer.backgroundColor = rgb(C_RED).CGColor;
    [rule.heightAnchor constraintEqualToConstant:2].active = YES;

    self.play = [NSButton buttonWithTitle:@"Play" target:self action:@selector(play:)];
    self.play.keyEquivalent = @"\r";
    self.play.controlSize = NSControlSizeLarge;
    self.play.bezelColor = rgb(C_RED);
    self.play.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    [self.play.widthAnchor constraintGreaterThanOrEqualToConstant:120].active = YES;

    restore = [NSButton buttonWithTitle:@"Restore Defaults" target:self action:@selector(restore:)];
    restore.controlSize = NSControlSizeLarge;
    versionNote = text_label(@"The game uses these settings when it starts. You can also change them in the game: "
                             @"select Enhancements in the main menu or the pause menu.",
                             [NSFont systemFontOfSize:11], C_HINT);
    self.banner = text_label(@"", [NSFont systemFontOfSize:12 weight:NSFontWeightMedium], C_WARN);
    self.banner.lineBreakMode = NSLineBreakByWordWrapping;
    self.banner.preferredMaxLayoutWidth = 330;
    self.banner.hidden = YES;
    versionNote.lineBreakMode = NSLineBreakByWordWrapping;
    versionNote.preferredMaxLayoutWidth = 330;
    notes = [NSStackView stackViewWithViews:@[ self.banner, versionNote ]];
    notes.orientation = NSUserInterfaceLayoutOrientationVertical;
    notes.alignment = NSLayoutAttributeLeading;
    notes.spacing = 4;
    buttons = [NSStackView stackViewWithViews:@[ restore, self.play ]];
    buttons.distribution = NSStackViewDistributionEqualSpacing;
    actions = [NSStackView stackViewWithViews:@[ notes, buttons ]];
    actions.orientation = NSUserInterfaceLayoutOrientationVertical;
    actions.alignment = NSLayoutAttributeLeading;
    actions.spacing = 12;
    [buttons.widthAnchor constraintEqualToAnchor:actions.widthAnchor].active = YES;
    [notes.widthAnchor constraintEqualToAnchor:actions.widthAnchor].active = YES;
    [actions.widthAnchor constraintEqualToConstant:330].active = YES;
    {
        NSLayoutConstraint *shortest = [actions.heightAnchor constraintEqualToConstant:0];
        shortest.priority = 500; /* as in panel() */
        shortest.active = YES;
    }

    /* Left: Graphics and HDR in one panel. Right: Game folder and Game at the top, the notes and the buttons at the
       bottom. The two columns have the same height, so Play is level with the bottom of the left panel. */
    leftStack = [NSStackView stackViewWithViews:@[
        [self groupWithTitle:@"Graphics" rows:graphics_rows count:NGRAPHICS panelWidth:480],
        [self groupWithTitle:@"HDR" rows:hdr_rows count:NHDR panelWidth:480],
    ]];
    leftStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    leftStack.alignment = NSLayoutAttributeLeading;
    leftStack.spacing = 24;
    for (NSView *g in leftStack.views) [g.widthAnchor constraintEqualToAnchor:leftStack.widthAnchor].active = YES;
    left = panel(leftStack, 480);
    rightStack = [NSStackView new];
    rightStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    rightStack.alignment = NSLayoutAttributeLeading;
    rightStack.spacing = 16;
    [rightStack addView:panel([self folderGroup], 330) inGravity:NSStackViewGravityTop];
    [rightStack addView:panel([self groupWithTitle:@"Game" rows:game_rows count:NGAME panelWidth:330], 330)
              inGravity:NSStackViewGravityTop];
    [rightStack addView:actions inGravity:NSStackViewGravityBottom];
    [rightStack setHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];
    right = rightStack;
    columns = [NSStackView stackViewWithViews:@[ left, right ]];
    columns.alignment = NSLayoutAttributeTop;
    columns.spacing = 16;
    [left.heightAnchor constraintEqualToAnchor:right.heightAnchor].active = YES;

    root = [NSStackView stackViewWithViews:@[ header, rule, columns ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 16;
    [root setCustomSpacing:0 afterView:header]; /* the glow of the logo is the space */
    [root setCustomSpacing:22 afterView:rule];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    content = self.window.contentView;
    [content addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:28],
        [root.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-28],
        [root.topAnchor constraintEqualToAnchor:content.topAnchor constant:30],
        [root.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-24],
        [rule.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [header.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    ]];
    [self.window setContentSize:content.fittingSize];
    self.window.initialFirstResponder = self.play;
}

- (void)showProblem:(NSString *)text {
    self.banner.stringValue = text != nil ? text : @"";
    self.banner.hidden = text == nil;
}

- (IBAction)choose:(id)sender {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    (void)sender;
    p.canChooseDirectories = YES;
    p.canChooseFiles = NO;
    p.allowsMultipleSelection = NO;
    p.prompt = @"Choose";
    p.message = @"Choose the installed game folder of Singularity (the folder that holds Binaries and RvGame).";
    if (dir[0] != 0) p.directoryURL = [NSURL fileURLWithPath:nsstr(dir) isDirectory:YES];
    [p beginSheetModalForWindow:self.window
              completionHandler:^(NSModalResponse r) {
                const char *fs;
                if (r != NSModalResponseOK || p.URL == nil) return;
                fs = p.URL.fileSystemRepresentation;
                if (fs == NULL || strlen(fs) >= sizeof self->dir) {
                    [self showProblem:@"The folder path is too long. Choose a folder with a shorter path."];
                    return;
                }
                memcpy(self->dir, fs, strlen(fs) + 1);
                [self showProblem:nil];
                [self showFolder];
              }];
}

- (IBAction)restore:(id)sender {
    int values[S_COUNT];
    (void)sender;
    for (int i = 0; i < S_COUNT; i++) values[i] = defs[i].def;
    [self showValues:values];
    [self showProblem:nil];
}

/* End the event loop of sing_launcher_run. The loop waits for the next event, so a posted event wakes it when the
   action came from outside the handling of an event (a menu action that AppKit sends later from the run loop). */
- (void)finishWithPlay:(BOOL)play {
    NSEvent *wake;
    if (self.finished) return;
    self.finished = YES;
    self.playChosen = play;
    wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                              location:NSZeroPoint
                         modifierFlags:0
                             timestamp:0
                          windowNumber:0
                               context:nil
                               subtype:0
                                 data1:0
                                 data2:0];
    if (wake == nil) launcher_fail(@"The window cannot be closed.", @"The wake event cannot be made.");
    [NSApp postEvent:wake atStart:NO];
}

- (IBAction)play:(id)sender {
    int values[S_COUNT];
    NSString *problem;
    (void)sender;
    [self showFolder];
    if (!dirOK) return;
    for (int i = 0; i < S_COUNT; i++) values[i] = value_at((setting_id)i, (int)self.popups[@(i)].indexOfSelectedItem);
    problem = write_settings(settingsPath, values);
    if (problem != nil) {
        [self showProblem:problem];
        return;
    }
    [self finishWithPlay:YES];
}

- (IBAction)quit:(id)sender {
    (void)sender;
    [self finishWithPlay:NO];
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self finishWithPlay:NO];
    return YES;
}

/* The quit Apple event (Quit in the Dock, log out, shut down). AppKit installs its own handler in finishLaunching,
   which the runtime calls only when the game starts; without this handler the event gets the error -1708 (not
   handled) and the window stays open. */
- (void)handleQuitEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)event;
    (void)reply;
    [self finishWithPlay:NO];
}
@end

/* The application menu while the window is open: Quit closes the window. The runtime makes its own menu later
   (cocoa.m app_init). */
static void launcher_menu(SingLauncher *l) {
    NSMenu *bar = [NSMenu new], *app = [NSMenu new];
    NSMenuItem *appItem = [NSMenuItem new], *quit;
    quit = [[NSMenuItem alloc] initWithTitle:@"Quit Singularity" action:@selector(quit:) keyEquivalent:@"q"];
    quit.target = l;
    [app addItem:quit];
    appItem.submenu = app;
    [bar addItem:appItem];
    NSApp.mainMenu = bar;
}

bool sing_launcher_run(const char *settings, const char *initial, sing_launcher_check_fn check, char *out, size_t n) {
    SingLauncher *l = [SingLauncher new];
    int values[S_COUNT];
    NSString *problem;
    if (strlen(settings) >= sizeof l->settingsPath) launcher_fail(@"The settings path is too long.", nsstr(settings));
    memcpy(l->settingsPath, settings, strlen(settings) + 1);
    l->check = check;
    l->dir[0] = 0;
    if (initial != NULL) {
        if (strlen(initial) >= sizeof l->dir) launcher_fail(@"The game folder path is too long.", nsstr(initial));
        memcpy(l->dir, initial, strlen(initial) + 1);
    }
    [l build];
    launcher_menu(l);
    problem = read_settings(settings, values);
    [l showValues:values];
    if (problem != nil)
        [l showProblem:[problem stringByAppendingString:@" The window shows the default values. Play writes a new file."]];
    [l showFolder];
    [l.window center];
    [NSApp activate];
    [l.window makeKeyAndOrderFront:nil];
    /* An event loop in the default run loop mode, not runModalForWindow:. AppKit sends the action of a main-menu item
       (Quit, Command-Q) later from the run loop, and a modal loop (NSModalPanelRunLoopMode) does not run it. */
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:l
                                                     andSelector:@selector(handleQuitEvent:withReplyEvent:)
                                                   forEventClass:kCoreEventClass
                                                      andEventID:kAEQuitApplication];
    while (!l.finished) {
        @autoreleasepool {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:NSDate.distantFuture inMode:NSDefaultRunLoopMode dequeue:YES];
            if (e != nil && e.type != NSEventTypeApplicationDefined) [NSApp sendEvent:e];
        }
    }
    /* The game installs the handler of AppKit (cocoa.m app_init). */
    [NSAppleEventManager.sharedAppleEventManager removeEventHandlerForEventClass:kCoreEventClass andEventID:kAEQuitApplication];
    [l.window orderOut:nil];
    if (!l.playChosen) return false;
    if (strlen(l->dir) >= n) launcher_fail(@"The game folder path is too long.", nsstr(l->dir));
    memcpy(out, l->dir, strlen(l->dir) + 1);
    return true;
}
