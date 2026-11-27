"""Adds the Enhancements page to the Video options menu of Singularity, and an Enhancements item to the main menu
and to the pause menu.

Usage: patch_ui.py <UI_SinglePlayer_SF.xxx of the game> <output file>

The input is the player's own copy of RvGame/CookedPC/UI_SinglePlayer_SF.xxx. The tool accepts only the file with
the SHA-256 value in SUPPORTED. The output is the same package, uncompressed, with a changed Scaleform movie
(UI_SinglePlayer.SPMenus). The runtime opens the output instead of the original (runtime/files.c, Override folder).

WARNING: the output contains the menus of the game. It is for this Mac only. Do not publish it.

Changes in the movie (sprite "VideoOptions", the Video options menu). All new rows are copies of the menu's own
CheckBox component. Each row has a key (enhKey). A click on a row sends "$ENH.next.<key>" to the game's Translate
function (com.raven.Translator uses the same channel). The runtime (runtime/sing_enh.c) changes the setting and gives
back the selected state and the label of the row.
  - The Video options page (page 0): the game's own items only. All new rows are hidden.
  - The Enhancements page (page 2): all enhancement settings in two columns (ENH_PAGE): Anti-Aliasing, Sharpening,
    Frame Generation, Ambient Occlusion, Global Illumination, Reflections and Contact Shadows in the menu's own
    column; Bloom, Tone Mapping, HDR Calibration, Field of View, Skip Intro Videos and Frame Rate
    Limit in the right column. The items of the game are not visible. The title is ENH_TITLE, and the help buttons are 10 units below
    the last row. The Enhancements item of the main menu and of the pause menu opens this page (patch_main_menu).
  - The HDR calibration page (page 1): "HDR Calibration" hides the rows of the Enhancements page and shows the rows
    HDR Output, HDR Peak, HDR Paper White and Back in the menu's own column, a label with instructions below them (a
    copy of the menu's OptionLabel component), and sends "$ENH.calib.on" at each frame (onEnterFrame) while the page
    is open. The runtime shows the HDR calibration test image while the requests come, so that the image goes away
    also when the game closes the menu (the game removes the menu without onUnload). "Back", and the Back key of
    the menu (Esc), show the Enhancements page again and send "$ENH.calib.off".
  - Key input: the menu gets a handleInput function (the focus handler of the movie gives each key to the parents of
    the focused row that have one). Up and Down move the focus in a fixed order (NAV0, NAV1 and NAV2: the menu's
    own column from top to bottom, then the right column); the focus handler does not move the focus to the
    nearest item on the screen. Up and Down do not move the focus while a drop-down list is open. On a row with a
    value (HDR Peak, Paper White, Field of View) Left and Right send "$ENH.prev.<key>" and "$ENH.next.<key>"; a
    click sends "$ENH.next.<key>". Other keys go to the focused row.
  - The selection bar of the menu (OptionSelection) covers the part of the column of the focused row on the
    Enhancements page, and the left column on the calibration page.
  - The "Bloom" row of the Enhancements page cycles through Off, Low, Medium and High (dual Kawase bloom). It also
    gives the game its own Bloom setting (on when the level is not Off). The game's own Bloom item of the Video
    options page sets the level too ("$ENH.game0.bloom": Off; "$ENH.game1.bloom": Medium when it was Off).
  - At load, each new row gets its label from "$ENH.label.<key>", and the bloom level follows the game's own Bloom
    setting.

Changes in the actions of the root of the movie (the main menu, the pause menu and the Options menu):
patch_main_menu.

Package format (this licensee version, file version 584, licensee version 126): the summary has the compression
flags at 0x61 and one compressed chunk (LZO1X blocks). The uncompressed image starts at chunk 0 with the summary
of an uncompressed package (no chunk entries). The output is that image, and its package flags do not have
PKG_StoreCompressed (0x02000000). The changed export (SPMenus) is written at the end of the file; its entry in the export table gets the
new offset and size. All other bytes do not change.
"""
import hashlib
import os
import struct
import sys

SUPPORTED = "c8cdb2e193b53781d7634eee88f2dc90fd168b5dcc639098441a2b489386984f"
PKG_TAG = 0x9E2A83C1
PKG_STORE_COMPRESSED = 0x02000000
SUMMARY_FLAGS_AT = 0x61          # CompressionFlags; the chunk array follows
MOVIE = "SPMenus"                # the GFxMovieInfo export that holds the menus
SPRITE_EXPORT = b"VideoOptions"  # the exported sprite of the Video options menu
CHECKBOX_EXPORT = b"CheckBox"    # the exported CheckBox component of the menu

# the new rows: (instance name, key of runtime/sing_enh.c or an action, page, row index). Page 1: the menu's own
# column on the HDR calibration page (row index 0 is one row above Fullscreen); page 2: the Enhancements page (the
# place is in ENH_PAGE). The Video options menu itself (page 0) has no new rows.
# The actions: "calibpage" (open the calibration page) and "back" (close it); their labels are ACTION_LABELS.
ROWS = [("EnhAA", "aa", 2, 0), ("EnhSharpen", "sharpen", 2, 0), ("EnhFG", "fg", 2, 0), ("EnhAO", "ao", 2, 0),
        ("EnhGI", "gi", 2, 0), ("EnhSSR", "ssr", 2, 0), ("EnhContact", "contact", 2, 0),
        ("EnhBloom", "bloom", 2, 0), ("EnhToneMap", "tonemap", 2, 0),
        ("EnhCalib", "calibpage", 2, 0), ("EnhFOV", "fov", 2, 0), ("EnhIntro", "intro", 2, 0),
        ("EnhFPS", "fps", 2, 0),
        ("EnhHDR", "hdr", 1, 0), ("EnhPeak", "peak", 1, 1), ("EnhPaper", "paper", 1, 2), ("EnhBack", "back", 1, 3)]
# page 2, the Enhancements page (the Enhancements item of the main menu and of the pause menu opens the Video options
# menu with this page): (row, column, row index). Column 0: the menu's own column; column 1: the right column, at the
# left edge of the Resolution drop-down menu.
ENH_PAGE = [("EnhAA", 0, -1), ("EnhSharpen", 0, 0), ("EnhFG", 0, 1), ("EnhAO", 0, 2), ("EnhGI", 0, 3),
            ("EnhSSR", 0, 4), ("EnhContact", 0, 5),
            ("EnhBloom", 1, -1), ("EnhToneMap", 1, 0), ("EnhCalib", 1, 1), ("EnhFOV", 1, 2),
            ("EnhIntro", 1, 3), ("EnhFPS", 1, 4)]
ENH_TITLE = "ENHANCEMENTS"      # the title of the menu on page 2 (the menu script writes titles in capitals)
ENH_ITEM = "Enhancements"       # the label of the new item of the main menu and of the pause menu
ENH_COMMAND = "Video"           # the command of the Video item of the Options menu (the game opens the Video options menu)
ENH_OPEN_FN = "EnhMenuOpen"     # the function of the new item: the runtime state "1" before the command "Options"
# the Up and Down order of the items of each page: the menu's own column from top to bottom, then the right column
NAV0 = ("Resolution", "Brightness", "Fullscreen", "HQDecals", "Bloom", "DepthofField", "Distortion", "Vsync")
NAV1 = ("EnhHDR", "EnhPeak", "EnhPaper", "EnhBack")
NAV2 = tuple(n for n, c, _ in ENH_PAGE if c == 0) + tuple(n for n, c, _ in ENH_PAGE if c == 1)
ACTION_LABELS = {"calibpage": "HDR Calibration", "back": "Back"}
ROW_STEP = 36.6    # the distance of two rows (the menu's rows are 36 to 37 pixels apart)
FIRST_DEPTH = 60   # display depths of the new rows (the menu uses 1 to 54)
BAR_DY = 18        # the selection bar: the y of a CheckBox row + 18, y scale 110 (the menu's ItemFocused)
BAR_HALF = 180.0   # the selection bar: half of its width at x scale 100 (its shape is -180 to 180)
COL_GAP = 12.0     # the left and the right part of the selection bar meet this far left of the right column
LEFT_ROWS = ("Brightness", "Fullscreen", "HQDecals", "DepthofField", "Distortion", "Bloom", "Vsync")
# the menu's own items (pages 1 and 2 hide them)
MAIN_ITEMS = ("ResolutionLabel", "Resolution") + LEFT_ROWS
MAIN_FOCUS = ("Resolution",) + LEFT_ROWS   # the items of MAIN_ITEMS that can get the focus
STEP_KEYS = ("peak", "paper", "fov")       # rows with a value: Left and Right change it
LABEL_EXPORT = b"OptionLabel"              # the label component of the menu (ResolutionLabel)
HELP_NAME = "EnhHelp"                      # the instructions of the calibration page, below its last row
HELP_TEXT = ("Left and Right change a value. HDR Peak: Auto uses all the brightness of the screen; else use the "
             "lowest value at which the disc in the bright square disappears. Paper White: the brightness of white "
             "menus and text.")
HELP_SIZE = 16     # font size of the instructions (the menu's labels use 20)
HELP_WIDTH = 300   # width of the instructions (the left column)


def fail(msg):
    sys.stderr.write("patch_ui.py: %s\n" % msg)
    sys.exit(1)


# ---------------------------------------------------------------- LZO1X (the format of lzo1x_decompress_safe)
def lzo1x(src, outlen):
    out = bytearray()
    ip = 0

    def need(k):
        if ip + k > len(src):
            fail("LZO data ends early")

    def match(dist, ln):
        s = len(out) - dist
        if s < 0:
            fail("LZO match before the start of the block")
        for k in range(ln):
            out.append(out[s + k])

    need(1)
    t = src[ip]
    if t > 17:
        t -= 17
        ip += 1
        need(t)
        out += src[ip:ip + t]
        ip += t
        state = 4 if t >= 4 else t
        need(1)
        t = src[ip]
        ip += 1
    else:
        state = 0
        t = src[ip]
        ip += 1
    while True:
        if t >= 64:
            need(1)
            ln = (t >> 5) - 1
            dist = ((t >> 2) & 7) + (src[ip] << 3) + 1
            ip += 1
            match(dist, ln + 2)
            s = t & 3
        elif t >= 32:
            ln = t & 31
            if ln == 0:
                need(1)
                while src[ip] == 0:
                    ln += 255
                    ip += 1
                    need(1)
                ln += 31 + src[ip]
                ip += 1
            need(2)
            v = src[ip] | src[ip + 1] << 8
            ip += 2
            match((v >> 2) + 1, ln + 2)
            s = v & 3
        elif t >= 16:
            ln = t & 7
            if ln == 0:
                need(1)
                while src[ip] == 0:
                    ln += 255
                    ip += 1
                    need(1)
                ln += 7 + src[ip]
                ip += 1
            need(2)
            v = src[ip] | src[ip + 1] << 8
            ip += 2
            dist = ((t & 8) << 11) + (v >> 2)
            if dist == 0:
                break
            match(dist + 16384, ln + 2)
            s = v & 3
        else:
            if state == 0:
                ln = t
                if ln == 0:
                    need(1)
                    while src[ip] == 0:
                        ln += 255
                        ip += 1
                        need(1)
                    ln += 15 + src[ip]
                    ip += 1
                need(ln + 3)
                out += src[ip:ip + ln + 3]
                ip += ln + 3
                state = 4
                need(1)
                t = src[ip]
                ip += 1
                continue
            need(1)
            if state == 4:
                match((t >> 2) + (src[ip] << 2) + 2049, 3)
            else:
                match((t >> 2) + (src[ip] << 2) + 1, 2)
            ip += 1
            s = t & 3
        state = s
        if s:
            need(s)
            out += src[ip:ip + s]
            ip += s
        need(1)
        t = src[ip]
        ip += 1
    if len(out) != outlen:
        fail("an LZO block gave %d bytes instead of %d" % (len(out), outlen))
    return bytes(out)


# ---------------------------------------------------------------- package
def uncompressed_image(d):
    if struct.unpack_from("<I", d, 0)[0] != PKG_TAG:
        fail("not an Unreal package")
    flags, n = struct.unpack_from("<II", d, SUMMARY_FLAGS_AT)
    if flags != 2 or n != 1:
        fail("unexpected compression (flags %d, %d chunks)" % (flags, n))
    uo, us, co, cs = struct.unpack_from("<IIII", d, SUMMARY_FLAGS_AT + 8)
    tail = SUMMARY_FLAGS_AT + 8 + 16 * n   # PackageSource, AdditionalPackagesToCook (count 0)
    if co != tail + 8 or struct.unpack_from("<I", d, tail + 4)[0] != 0:
        fail("unexpected summary after the chunk array")
    summary = bytearray(d[:SUMMARY_FLAGS_AT] + struct.pack("<II", 0, 0) + d[tail:tail + 8])
    # PackageFlags (after the folder name): the uncompressed package does not have PKG_StoreCompressed
    fl_at = 16 + struct.unpack_from("<i", d, 12)[0]
    if not 0 < fl_at < SUMMARY_FLAGS_AT:
        fail("unexpected folder name in the summary")
    flags_pkg = struct.unpack_from("<I", summary, fl_at)[0]
    if not flags_pkg & PKG_STORE_COMPRESSED:
        fail("the compressed package does not have the StoreCompressed flag")
    struct.pack_into("<I", summary, fl_at, flags_pkg & ~PKG_STORE_COMPRESSED)
    if len(summary) != uo:
        fail("the uncompressed summary has %d bytes, the chunk starts at %d" % (len(summary), uo))
    tag, bs, csz, usz = struct.unpack_from("<IIII", d, co)
    if tag != PKG_TAG or usz != us or bs == 0:
        fail("bad chunk header")
    nb = (usz + bs - 1) // bs
    p = co + 16 + 8 * nb
    body = bytearray()
    for i in range(nb):
        c, u = struct.unpack_from("<II", d, co + 16 + 8 * i)
        if p + c > len(d):
            fail("a compressed block ends after the end of the file")
        body += lzo1x(d[p:p + c], u)
        p += c
    if len(body) != us:
        fail("the chunk gave %d bytes instead of %d" % (len(body), us))
    return summary + body


class Package:
    def __init__(self, d):
        self.d = d
        self.p = 12
        self.fstr()
        (self.pkgflags, nc, no, ec, eo, ic, io) = struct.unpack_from("<7I", d, self.p)
        self.p = no
        self.names = []
        for _ in range(nc):
            self.names.append(self.fstr())
            self.p += 8
        self.p = eo
        self.exports = []
        for _ in range(ec):
            entry = self.p
            cls, sup, outer, on, onum, arch = struct.unpack_from("<iiiiii", d, self.p)
            self.p += 24 + 8
            size_at = self.p
            size, off = struct.unpack_from("<iI", d, self.p)
            self.p += 8 + 4
            n = struct.unpack_from("<i", d, self.p)[0]
            self.p += 4 + 4 * n + 20
            self.exports.append(dict(name=self.names[on], onum=onum, outer=outer, size=size, off=off,
                                     size_at=size_at, entry=entry))

    def fstr(self):
        n = struct.unpack_from("<i", self.d, self.p)[0]
        self.p += 4
        if n < 0:
            v = bytes(self.d[self.p:self.p - 2 * n]).decode("utf-16-le")
            self.p += -2 * n
        else:
            v = bytes(self.d[self.p:self.p + n]).decode("latin-1")
            self.p += n
        return v.rstrip("\0")


# ---------------------------------------------------------------- SWF
class Bits:
    def __init__(self, d, p):
        self.d, self.p, self.bit = d, p, 0

    def ub(self, n):
        v = 0
        for _ in range(n):
            v = (v << 1) | ((self.d[self.p] >> (7 - self.bit)) & 1)
            self.bit += 1
            if self.bit == 8:
                self.bit, self.p = 0, self.p + 1
        return v


def swf_tags(d, p, end):
    """(code, header position, data position, data length) of the tags from p to the End tag or end"""
    out = []
    while p < end:
        h = struct.unpack_from("<H", d, p)[0]
        hp = p
        p += 2
        code, ln = h >> 6, h & 63
        if ln == 63:
            ln = struct.unpack_from("<I", d, p)[0]
            p += 4
        if p + ln > end:
            fail("a SWF tag ends after its parent")
        out.append((code, hp, p, ln))
        p += ln
        if code == 0:
            break
    return out


def tag(code, data):
    return struct.pack("<HI", (code << 6) | 63, len(data)) + data


def matrix(tx, ty, sx=None, sy=None):
    """MATRIX record: a translation (twips) and optionally a scale (16.16 fixed point)"""
    bits = ""
    if sx is None:
        bits += "0"
    else:
        sc = [int(round(sx * 65536)), int(round(sy * 65536))]
        nb = max(abs(v).bit_length() for v in sc) + 1
        bits += "1" + format(nb, "05b") + "".join(format(v & ((1 << nb) - 1), "0%db" % nb) for v in sc)
    vals = [int(round(tx * 20)), int(round(ty * 20))]
    nbits = max(max(abs(v).bit_length() for v in vals) + 1, 1)
    bits += "0" + format(nbits, "05b")
    for v in vals:
        bits += format(v & ((1 << nbits) - 1), "0%db" % nbits)
    bits += "0" * (-len(bits) % 8)
    return bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8))


# ---- ActionScript 2 assembler (SWF action records)
def a_push(*items):
    b = bytearray()
    for it in items:
        if isinstance(it, bool):
            b += bytes([5, 1 if it else 0])
        elif isinstance(it, int):
            b += bytes([7]) + struct.pack("<i", it)
        elif isinstance(it, float):
            b += bytes([1]) + struct.pack("<f", it)
        elif isinstance(it, str):
            b += bytes([0]) + it.encode("latin-1") + b"\0"
        elif it is None:
            b += bytes([2])
        else:
            fail("push of an unsupported value")
    return bytes([0x96]) + struct.pack("<H", len(b)) + bytes(b)


A_POP, A_GETVAR, A_SETVAR, A_GETMEM, A_SETMEM = b"\x17", b"\x1c", b"\x1d", b"\x4e", b"\x4f"
A_CALLMETHOD, A_INITARRAY, A_ADD2, A_EQUALS2, A_NOT = b"\x52", b"\x42", b"\x47", b"\x49", b"\x12"
A_GREATER, A_TONUMBER = b"\x67", b"\x4a"
A_SUBTRACT, A_AND, A_RETURN, A_NEWOBJECT, A_DEFLOCAL = b"\x0b", b"\x10", b"\x3e", b"\x40", b"\x3c"


def a_if(offset):
    return b"\x9d" + struct.pack("<Hh", 2, offset)


def a_function(name, params, body):
    b = name.encode("latin-1") + b"\0" + struct.pack("<H", len(params))
    for prm in params:
        b += prm.encode("latin-1") + b"\0"
    b += struct.pack("<H", len(body))
    return b"\x9b" + struct.pack("<H", len(b)) + b + body


def a_var(name):
    return a_push(name) + A_GETVAR


def a_this_member(name):
    return a_var("this") + a_push(name) + A_GETMEM


def a_delegate(method, nargs_pushed):
    """the call gfx.io.GameDelegate.call(method, ...) with the other arguments already pushed (reverse order)"""
    return (a_push(method, nargs_pushed + 1) + a_var("gfx") + a_push("io") + A_GETMEM + a_push("GameDelegate") +
            A_GETMEM + a_push("call") + A_CALLMETHOD + A_POP)


def a_call_this(method, nargs):
    """this[method](...) with the arguments already pushed (reverse order); the result is dropped"""
    return a_push(nargs) + a_var("this") + a_push(method) + A_CALLMETHOD + A_POP


def a_set_sel(prop, value):
    """OptionSelection[prop] = value (an int, a bool, or a value already pushed when value is None)"""
    return a_var("OptionSelection") + a_push(prop, value) + A_SETMEM


A_OR, A_JUMP, A_CALLFUNC = b"\x11", b"\x99", b"\x3d"


def a_jump(offset):
    return A_JUMP + struct.pack("<Hh", 2, offset)


def a_ifelse(cond, then, other):
    """if (cond) { then } else { other }"""
    then = then + a_jump(len(other))
    return cond + A_NOT + a_if(len(then)) + then + other


def enh_actions(bar, place2):
    def listen(inst, ev, fn):
        return a_push(fn) + a_var("this") + a_push(ev, 3) + a_var(inst) + a_push("addEventListener") + A_CALLMETHOD + A_POP

    def cmd_call(row, op, key):
        return a_var(row) + a_push(key, op) + a_call_this("EnhCmd", 3)

    def call1(fn, inst):
        return a_var(inst) + a_call_this(fn, 1)
    # function EnhRecv(s) { this.enhR = s; }
    recv = a_var("this") + a_push("enhR") + a_var("s") + A_SETMEM
    # function EnhCmd(op, key, row): the Translate request "$ENH.<op>.<key>"; the reply is the selected state
    # ("0" or "1") followed by the label of the row (a reply of one character changes nothing)
    cmd = a_var("this") + a_push("enhR", "") + A_SETMEM
    cmd += a_push("EnhRecv") + a_var("this")
    cmd += a_push("$ENH.") + a_var("op") + A_ADD2 + a_push(".") + A_ADD2 + a_var("key") + A_ADD2 + a_push(1) + A_INITARRAY
    cmd += a_delegate("Translate", 3)
    apply = a_var("row") + a_push("selected")
    apply += a_push(0, 1) + a_this_member("enhR") + a_push("charAt") + A_CALLMETHOD + a_push("1") + A_EQUALS2 + A_SETMEM
    apply += a_var("row") + a_push("label")
    apply += a_push(1, 1) + a_this_member("enhR") + a_push("substr") + A_CALLMETHOD + A_SETMEM
    cmd += a_this_member("enhR") + a_push("length") + A_GETMEM + a_push(1) + A_GREATER + A_NOT + a_if(len(apply)) + apply
    # function EnhClick(event): an action row opens or closes the calibration page; another row steps its setting
    key_of = a_var("event") + a_push("target") + A_GETMEM + a_push("enhKey") + A_GETMEM
    # an action row is not a check box: it stays not selected (the CheckBox component changes selected at a click)
    unsel = a_var("event") + a_push("target") + A_GETMEM + a_push("selected", False) + A_SETMEM
    to1 = unsel + a_call_this("EnhPage1", 0)
    to0 = unsel + a_call_this("EnhPage2", 0)
    step = a_var("event") + a_push("target") + A_GETMEM + key_of + a_push("next") + a_call_this("EnhCmd", 3)
    # the Bloom row of page 2 (EnhBloom): the game's own Bloom setting and its row follow (on when the level is not Off)
    sel = a_var("event") + a_push("target") + A_GETMEM + a_push("selected") + A_GETMEM
    game_bloom = a_var("Bloom") + a_push("selected") + sel + A_SETMEM + sel + a_push(1) + A_INITARRAY
    game_bloom += a_delegate("BloomChanged", 1)
    step += key_of + a_push("bloom") + A_EQUALS2 + A_NOT + a_if(len(game_bloom)) + game_bloom
    click = key_of + a_push("calibpage") + A_EQUALS2 + A_NOT + a_if(len(to1)) + to1
    click += key_of + a_push("back") + A_EQUALS2 + A_NOT + a_if(len(to0)) + to0
    click += key_of + a_push("calibpage") + A_EQUALS2 + key_of + a_push("back") + A_EQUALS2 + A_OR + a_if(len(step)) + step
    # function BloomChanged(event): the game's own Bloom row of the Video options menu: the game gets its Bloom
    # setting, as before; the bloom level follows ("$ENH.game0.bloom": Off; "$ENH.game1.bloom": Medium when it was Off)
    bloom = a_var("Bloom") + a_push("selected") + A_GETMEM + a_push(1) + A_INITARRAY + a_delegate("BloomChanged", 1)
    bloom += a_var("EnhBloom") + a_push("bloom", "game") + a_var("Bloom") + a_push("selected") + A_GETMEM + A_TONUMBER
    bloom += A_ADD2 + a_call_this("EnhCmd", 3)
    # function EnhHide(r): a visible item r (enhHidden not true) keeps its disabled state in enhDis, is disabled (no
    # focus) and is not visible. A hidden item does not change, so that a page can hide items that are hidden.
    hide = a_var("r") + a_push("enhDis") + a_var("r") + a_push("disabled") + A_GETMEM + A_SETMEM
    hide += a_var("r") + a_push("disabled", True) + A_SETMEM + a_var("r") + a_push("_visible", False) + A_SETMEM
    hide += a_var("r") + a_push("enhHidden", True) + A_SETMEM
    hide = a_var("r") + a_push("enhHidden") + A_GETMEM + a_if(len(hide)) + hide
    # function EnhShow(r): a hidden item r is visible with its disabled state from enhDis
    show = a_var("r") + a_push("_visible", True) + A_SETMEM
    show += a_var("r") + a_push("disabled") + a_var("r") + a_push("enhDis") + A_GETMEM + A_SETMEM
    show += a_var("r") + a_push("enhHidden", False) + A_SETMEM
    show = a_var("r") + a_push("enhHidden") + A_GETMEM + A_NOT + a_if(len(show)) + show
    # function EnhPage1() and EnhPage2(): the calibration page and the Enhancements page
    calib = [r[0] for r in ROWS if r[2] == 1]
    enh = [n for n, _, _ in ENH_PAGE]
    managed = list(MAIN_ITEMS) + [r[0] for r in ROWS] + [HELP_NAME]

    def set_focus_of(code_item):
        return code_item + a_push(1) + a_var("Selection") + a_push("setFocus") + A_CALLMETHOD + A_POP

    def set_focus(inst):
        return set_focus_of(a_var(inst))

    def nav(order):
        """the Up and Down links of the items of one page (enhUp, enhDown); the first and the last item keep the focus"""
        b = b""
        for k, inst in enumerate(order):
            for link, j in (("enhUp", max(k - 1, 0)), ("enhDown", min(k + 1, len(order) - 1))):
                b += a_var(inst) + a_push(link) + a_var(order[j]) + A_SETMEM
        return b

    def page(num, show_list, state, labels, focus, order):
        b = b"".join(call1("EnhHide", n) for n in managed if n not in show_list)
        b += b"".join(call1("EnhShow", n) for n in show_list)
        b += a_var("this") + a_push("enhPage", num) + A_SETMEM
        # page 1: "$ENH.calib.on" at each frame; page 2: no more requests
        b += a_var("this") + a_push("onEnterFrame")
        b += (a_function("", [], cmd_call("EnhCalib", "calib", "on")) if state == "on" else a_push(None)) + A_SETMEM
        b += cmd_call("EnhCalib", "calib", state)
        b += b"".join(cmd_call(r[0], "label", r[1]) for r in ROWS if r[0] in labels and r[1] not in ACTION_LABELS)
        b += nav(order) + set_focus(focus)
        return b
    page1 = page(1, calib + [HELP_NAME], "on", calib, "EnhHDR", NAV1)
    page2 = page(2, enh, "off", enh, "EnhCalib", NAV2)   # after the calibration page; onLoad then focuses enh[0]
    # the new onLoad: the menu's own onLoad, then the bloom level from the game's setting, the labels and the
    # listeners of the new rows (all of them not visible); without the calibration image
    load = a_push(0) + a_var("this") + a_push("enhLoad0") + A_CALLMETHOD + A_POP
    load += a_var("EnhBloom") + a_push("bloom", "game") + a_var("Bloom") + a_push("selected") + A_GETMEM + A_TONUMBER
    load += A_ADD2 + a_call_this("EnhCmd", 3)
    for inst, key, _, _ in ROWS:
        if key in ACTION_LABELS:
            load += a_var(inst) + a_push("label", ACTION_LABELS[key]) + A_SETMEM
        elif key != "bloom":
            load += cmd_call(inst, "label", key)
        load += listen(inst, "click", "EnhClick") + listen(inst, "focusIn", "EnhFocus")
    # the instructions: several lines in the left column, smaller than the labels of the rows
    def tf_set(prop, val):
        return a_var(HELP_NAME) + a_push("textField") + A_GETMEM + a_push(prop, val) + A_SETMEM

    def tf_call(method):
        return a_var("enhTF") + a_push(1) + a_var(HELP_NAME) + a_push("textField") + A_GETMEM + a_push(method) + A_CALLMETHOD + A_POP
    load += a_push("enhTF", 0, "TextFormat") + A_NEWOBJECT + A_SETVAR
    load += a_var("enhTF") + a_push("size", HELP_SIZE) + A_SETMEM
    load += tf_set("multiline", True) + tf_set("wordWrap", True) + tf_set("_width", HELP_WIDTH) + tf_set("autoSize", "left")
    load += tf_call("setNewTextFormat")
    load += a_var(HELP_NAME) + a_push("text", HELP_TEXT) + A_SETMEM
    load += tf_call("setTextFormat")
    load += call1("EnhHide", HELP_NAME)
    load += a_var("this") + a_push("enhPage", 0) + A_SETMEM
    load += cmd_call("EnhCalib", "calib", "off")
    load += nav(NAV0)
    # the Enhancements mode (the Enhancements item of the main menu or of the pause menu, patch_main_menu: the runtime
    # state "1"): the state "2" (the page is open), page 2 and the title ENH_TITLE
    enh_mode = a_push(None) + a_push("menu", "back") + a_call_this("EnhCmd", 3)
    enh_mode += a_call_this("EnhPage2", 0) + set_focus(enh[0])
    enh_mode += a_var("_root") + a_push("Title") + A_GETMEM + a_push("MajorTitle") + A_GETMEM + a_push("text", ENH_TITLE) + A_SETMEM
    # the help buttons (_global.HelpText.HelpContainer): 10 units below the last row of page 2, at most at 630 (the
    # menu script puts them 10 units below the menu, at most at 630; the menu has the height of the main page)
    bottom = max(v[1] for v in place2.values()) + ROW_STEP
    enh_mode += a_push("pt", 0, "Object") + A_NEWOBJECT + A_DEFLOCAL
    enh_mode += a_var("pt") + a_push("x", 0) + A_SETMEM + a_var("pt") + a_push("y", float(bottom)) + A_SETMEM
    enh_mode += a_var("pt") + a_push(1) + a_var("this") + a_push("localToGlobal") + A_CALLMETHOD + A_POP
    enh_mode += a_var("_global") + a_push("HelpText") + A_GETMEM + a_push("HelpContainer") + A_GETMEM + a_push("_y", 630)
    enh_mode += a_var("pt") + a_push("y") + A_GETMEM + a_push(10) + A_ADD2 + a_push(2) + a_var("Math") + a_push("min")
    enh_mode += A_CALLMETHOD + A_SETMEM
    load += a_push(None) + a_push("menu", "get") + a_call_this("EnhCmd", 3)
    load += a_this_member("enhR") + a_push("1") + A_EQUALS2 + A_NOT + a_if(len(enh_mode)) + enh_mode
    # function onUnload(): the menu closes; no calibration image
    unload = cmd_call("EnhCalib", "calib", "off")
    # the selection bar: EnhFocus (a new row: the part and the y of the row, enhBarX, enhBarXS and enhBarY). The
    # menu's own items keep the menu's own selection bar (full width).
    focus = a_set_sel("_visible", True) + a_set_sel("_yscale", 110)
    for prop, var in (("_y", "enhBarY"), ("_x", "enhBarX"), ("_xscale", "enhBarXS")):
        focus += a_var("OptionSelection") + a_push(prop) + a_var("e") + a_push("target") + A_GETMEM + a_push(var) + A_GETMEM + A_SETMEM
    # function handleInput(details, pathToFocus): the focused row is the last item of pathToFocus
    def det(m):
        return a_var("details") + a_push(m) + A_GETMEM

    def eq(code_a, v):
        return code_a + a_push(v) + A_EQUALS2
    hin = a_push("f") + a_var("pathToFocus") + a_var("pathToFocus") + a_push("length") + A_GETMEM + a_push(1)
    hin += A_SUBTRACT + A_GETMEM + A_DEFLOCAL
    back_code = (a_var("_root") + a_push("HelpText") + A_GETMEM + a_push("mHelpInfo") + A_GETMEM + a_var("com") +
                 a_push("raven") + A_GETMEM + a_push("HelpText") + A_GETMEM + a_push("BACK") + A_GETMEM + A_GETMEM +
                 a_push("code") + A_GETMEM)
    is_back = eq(det("code"), 27) + eq(det("navEquivalent"), "escape") + A_OR + det("code") + back_code + A_EQUALS2 + A_OR
    cond = eq(a_this_member("enhPage"), 1) + eq(det("value"), "keyUp") + A_AND + is_back + A_AND
    body = a_call_this("EnhPage2", 0) + a_push(True) + A_RETURN
    hin += cond + A_NOT + a_if(len(body)) + body
    down = eq(det("value"), "keyDown") + eq(det("value"), "keyHold") + A_OR
    # Up and Down: the focus goes to the link of the focused item (enhUp, enhDown), not to the nearest item on the
    # screen (Selection.moveFocus of the focus handler). An open drop-down menu (isOpen) gets the keys.
    for nav_key, link in (("down", "enhDown"), ("up", "enhUp")):
        body = set_focus_of(a_var("f") + a_push(link) + A_GETMEM) + a_push(True) + A_RETURN
        cond = down + eq(det("navEquivalent"), nav_key) + A_AND
        cond += eq(a_var("f") + a_push(link) + A_GETMEM, None) + A_NOT + A_AND
        cond += eq(a_var("f") + a_push("isOpen") + A_GETMEM, True) + A_NOT + A_AND
        hin += cond + A_NOT + a_if(len(body)) + body
    press = down + eq(a_var("f") + a_push("enhStep") + A_GETMEM, True) + A_AND
    for nav, op in (("left", "prev"), ("right", "next")):
        body = a_var("f") + a_var("f") + a_push("enhKey") + A_GETMEM + a_push(op) + a_call_this("EnhCmd", 3)
        body += a_push(True) + A_RETURN
        hin += press + eq(det("navEquivalent"), nav) + A_AND + A_NOT + a_if(len(body)) + body
    hin += a_push("n", 0) + a_var("pathToFocus") + a_push("shift") + A_CALLMETHOD + A_DEFLOCAL
    hin += a_var("pathToFocus") + a_var("details") + a_push(2) + a_var("n") + a_push("handleInput") + A_CALLMETHOD + A_RETURN
    code = a_function("EnhRecv", ["s"], recv) + a_function("EnhCmd", ["op", "key", "row"], cmd)
    code += a_function("handleInput", ["details", "pathToFocus"], hin)
    code += a_function("EnhClick", ["event"], click) + a_function("BloomChanged", ["event"], bloom)
    code += a_function("EnhHide", ["r"], hide) + a_function("EnhShow", ["r"], show)
    code += a_function("EnhPage1", [], page1) + a_function("EnhPage2", [], page2)
    code += a_function("EnhFocus", ["e"], focus)
    code += a_push("enhLoad0") + a_var("onLoad") + A_SETVAR
    code += a_push("onLoad") + a_function("", [], load) + A_SETVAR
    code += a_push("onUnload") + a_function("", [], unload) + A_SETVAR
    return code + b"\0"


def help_tag(depth, char, x, y):
    """the label of the instructions: the parameters of the menu's own ResolutionLabel, not visible"""
    init = a_push("autoSize", False) + A_SETVAR + a_push("disabled", True) + A_SETVAR
    init += a_push("textID", "") + A_SETVAR + a_push("visible", False) + A_SETVAR + b"\0"
    construct = 0x00040000
    actions = struct.pack("<HI", 0, construct) + struct.pack("<II", construct, len(init)) + init + struct.pack("<I", 0)
    body = bytes([0xA6]) + struct.pack("<HH", depth, char) + matrix(x, y) + HELP_NAME.encode("latin-1") + b"\0" + actions
    return tag(26, body)


def row_tag(depth, char, name, key, x, y, bar_x, bar_xs, bar_y, shown):
    """a new row: the parameters of the menu's own CheckBox rows, the key, the selection bar and the page state"""
    init = a_push("data", "") + A_SETVAR + a_push("disableConstraints", False) + A_SETVAR
    init += a_push("disabled", not shown) + A_SETVAR + a_push("labelID", "") + A_SETVAR
    init += a_push("selected", False) + A_SETVAR + a_push("visible", shown) + A_SETVAR
    init += a_push("enhKey", key) + A_SETVAR + a_push("enhDis", False) + A_SETVAR
    init += a_push("enhHidden", not shown) + A_SETVAR + a_push("enhStep", key in STEP_KEYS) + A_SETVAR
    init += a_push("enhBarX", bar_x) + A_SETVAR + a_push("enhBarXS", bar_xs) + A_SETVAR + a_push("enhBarY", bar_y) + A_SETVAR + b"\0"
    construct = 0x00040000
    actions = struct.pack("<HI", 0, construct) + struct.pack("<II", construct, len(init)) + init + struct.pack("<I", 0)
    body = bytes([0xA6]) + struct.pack("<HH", depth, char) + matrix(x, y) + name.encode("latin-1") + b"\0" + actions
    return tag(26, body)


def exports_of(swf, tags):
    out = {}
    for code, hp, p, ln in tags:
        if code == 56:
            n = struct.unpack_from("<H", swf, p)[0]
            q = p + 2
            for _ in range(n):
                cid = struct.unpack_from("<H", swf, q)[0]
                e = swf.index(b"\0", q + 2)
                out[bytes(swf[q + 2:e])] = cid
                q = e + 1
    return out


def placed_names(swf, p, ln):
    """instance name -> (x, y, x scale, y scale) of the PlaceObject2 tags of one sprite (scale 1.0 without one)"""
    out = {}
    for code, hp, q, l in swf_tags(swf, p + 4, p + ln):
        if code != 26:
            continue
        f = swf[q]
        r = q + 3
        if f & 2:
            r += 2
        x = y = None
        sx = sy = 1.0

        def sb(b, n):
            v = b.ub(n)
            return v - (1 << n) if n and v & (1 << (n - 1)) else v
        if f & 4:
            b = Bits(swf, r)
            if b.ub(1):
                n = b.ub(5)
                sx, sy = sb(b, n) / 65536.0, sb(b, n) / 65536.0
            if b.ub(1):
                n = b.ub(5)
                b.ub(2 * n)
            n = b.ub(5)
            x, y = sb(b, n) / 20.0, sb(b, n) / 20.0
            r = b.p + (1 if b.bit else 0)
        if f & 8:
            fail("unexpected color transform in the menu sprite")
        if f & 0x10:
            r += 2
        if f & 0x20:
            e = swf.index(b"\0", r)
            out[bytes(swf[r:e]).decode("latin-1")] = (x, y, sx, sy)
    return out


def patch_swf(swf):
    if swf[:3] != b"GFX" or struct.unpack_from("<I", swf, 4)[0] != len(swf):
        fail("the movie is not an uncompressed GFx file of the expected length")
    nb = swf[8] >> 3
    start = 8 + (5 + 4 * nb + 7) // 8 + 4
    tags = swf_tags(swf, start, len(swf))
    ex = exports_of(swf, tags)
    for need in (SPRITE_EXPORT, CHECKBOX_EXPORT, LABEL_EXPORT):
        if need not in ex:
            fail("the movie has no %s export" % need.decode())
    sid, cb, lb = ex[SPRITE_EXPORT], ex[CHECKBOX_EXPORT], ex[LABEL_EXPORT]
    sprite = [t for t in tags if t[0] == 39 and struct.unpack_from("<H", swf, t[2])[0] == sid]
    if len(sprite) != 1:
        fail("the sprite %d is not in the movie" % sid)
    code, hp, p, ln = sprite[0]
    names = placed_names(swf, p, ln)
    for need in MAIN_ITEMS + ("OptionSelection",):
        if need not in names or names[need][0] is None:
            fail("the Video options menu has no item %s with a position" % need)
    for inst in [r[0] for r in ROWS] + [HELP_NAME]:
        if inst in names:
            fail("the Video options menu already has an item %s (the input is already changed)" % inst)
    inner = swf_tags(swf, p + 4, p + ln)
    show = [t for t in inner if t[0] == 1]
    if len(show) != 1 or inner[-1][0] != 0:
        fail("the Video options menu does not have one frame")
    # the selection bar: x scale in percent; the full bar is the menu's own placement
    col_x = names["Resolution"][0]
    sel = names["OptionSelection"]
    left, right, split = sel[0] - BAR_HALF * sel[2], sel[0] + BAR_HALF * sel[2], col_x - COL_GAP
    if not left < split < right:
        fail("the selection bar (%.1f to %.1f) does not span the right column (%.1f)" % (left, right, col_x))
    bar = dict(x=int(round(sel[0])), xs=int(round(sel[2] * 100)),
               lx=int(round((left + split) / 2)), lxs=int(round((split - left) / (2 * BAR_HALF) * 100)),
               rx=int(round((split + right) / 2)), rxs=int(round((right - split) / (2 * BAR_HALF) * 100)))
    # place(True, row): the menu's own column (page 1, and column 0 of page 2); place(False, row): the right column,
    # at the left edge of the Resolution drop-down menu (column 1 of page 2); page 2 uses the places of ENH_PAGE
    def place(left, row):
        cy = names["Fullscreen"][1] + (row - 1) * ROW_STEP
        x = names["Fullscreen"][0] if left else col_x
        bx, bxs = (bar["lx"], bar["lxs"]) if left else (bar["rx"], bar["rxs"])
        return x, round(cy, 1), bx, bxs, int(round(cy + BAR_DY))
    place2 = {inst: place(col == 0, row) for inst, col, row in ENH_PAGE}
    row_insts = [r[0] for r in ROWS]
    for inst in place2:
        if inst not in row_insts and inst not in MAIN_ITEMS:
            fail("internal error: the item %s of ENH_PAGE is not a row of the menu" % inst)
    for inst, key, pg, row in ROWS:
        if pg == 2 and inst not in place2:
            fail("internal error: the row %s of page 2 has no place in ENH_PAGE" % inst)
    for order in (NAV0, NAV1, NAV2):
        for inst in order:
            if inst not in row_insts and inst not in MAIN_FOCUS:
                fail("internal error: the item %s of a focus order is not a row of the menu" % inst)
    add = b""
    for k, (inst, key, pg, row) in enumerate(ROWS):
        pl = place2[inst] if pg == 2 else place(True, row)
        add += row_tag(FIRST_DEPTH + 2 * k, cb, inst, key, pl[0], pl[1], pl[2], pl[3], pl[4], pg == 0)
    last = max(r[3] for r in ROWS if r[2] == 1)
    add += help_tag(FIRST_DEPTH + 2 * len(ROWS), lb, names["Fullscreen"][0], names["Fullscreen"][1] + last * ROW_STEP + 6)
    add += tag(12, enh_actions(bar, place2))
    ins = show[0][1]
    head = struct.pack("<HI", (39 << 6) | 63, ln + len(add))
    new = swf[:hp] + head + swf[p:ins] + add + swf[ins:p + ln] + swf[p + ln:]
    new = bytearray(new)
    struct.pack_into("<I", new, 4, len(new))
    # check: the changed sprite has all rows
    t2 = swf_tags(new, start, len(new))
    s2 = [t for t in t2 if t[0] == 39 and struct.unpack_from("<H", new, t[2])[0] == sid][0]
    n2 = placed_names(new, s2[2], s2[3])
    for inst, _, _, _ in ROWS:
        if inst not in n2:
            fail("internal error: the row %s is not in the changed sprite" % inst)
    new = patch_main_menu(bytes(new), start)
    struct.pack_into("<I", new, 4, len(new))
    return bytes(new)


def action_list(b, p, end):
    """(position, action code, length with the header) of the actions from p to end"""
    out = []
    while p < end:
        op = b[p]
        n = 3 + struct.unpack_from("<H", b, p + 1)[0] if op >= 0x80 else 1
        if p + n > end:
            fail("an action ends after the end of its DoAction tag")
        out.append((p, op, n))
        p += n
    return out


def push_values(b, p, n, pool):
    """the values of the push action at p (length n with the header); constants of the pool as strings"""
    out = []
    q, e = p + 3, p + n
    while q < e:
        t = b[q]
        q += 1
        if t == 0:
            z = b.index(b"\0", q)
            out.append(bytes(b[q:z]).decode("latin-1"))
            q = z + 1
        elif t in (1, 7):
            out.append(struct.unpack_from("<f" if t == 1 else "<i", b, q)[0])
            q += 4
        elif t in (2, 3):
            out.append(None)
        elif t in (4, 5):
            out.append(("reg" if t == 4 else "bool", b[q]))
            q += 1
        elif t == 6:
            out.append(("double", bytes(b[q:q + 8])))
            q += 8
        elif t in (8, 9):
            i = b[q] if t == 8 else struct.unpack_from("<H", b, q)[0]
            q += 1 if t == 8 else 2
            if i >= len(pool):
                fail("a push action uses constant %d of a pool of %d" % (i, len(pool)))
            out.append(pool[i])
        else:
            fail("a push action has the unknown value type %d" % t)
    return out


def root_insert(swf, start, fname, ins, after=None):
    """Puts the actions ins into the function fname of the DoAction tags of the root: after the call
    push(<after>), callFunction, pop, or at the start of the body when after is None. Returns (movie, position of the
    DoAction tag header, length of the new tag)."""
    tags = swf_tags(swf, start, len(swf))
    found = []
    nm = fname.encode("latin-1") + b"\0"
    for code, hp, p, ln in tags:
        if code != 12:
            continue
        for q, op, n in action_list(swf, p, p + ln):
            if op in (0x8e, 0x9b) and swf[q + 3:q + 3 + len(nm)] == nm:
                found.append((hp, p, ln, q, n))
    if len(found) != 1:
        fail("the movie does not have one function %s (%d)" % (fname, len(found)))
    hp, p, ln, fq, fn = found[0]
    body = fq + fn
    body_end = body + struct.unpack_from("<H", swf, fq + fn - 2)[0]
    if body_end > p + ln:
        fail("the function %s ends after its DoAction tag" % fname)
    # the actions of the DoAction (the bodies of the functions are part of the list); the constant pool of each
    acts = action_list(swf, p, p + ln)
    pool, at = [], body if after is None else None
    for k, (q, op, n) in enumerate(acts):
        if op == 0x88:
            cnt = struct.unpack_from("<H", swf, q + 3)[0]
            pool, r = [], q + 5
            for _ in range(cnt):
                z = swf.index(b"\0", r)
                pool.append(bytes(swf[r:z]).decode("latin-1"))
                r = z + 1
        if after is not None and body <= q < body_end and op == 0x96 and k + 2 < len(acts):
            if push_values(swf, q, n, pool) == after and acts[k + 1][1] == 0x3d and acts[k + 2][1] == 0x17:
                if at is not None:
                    fail("%s has the call %r two times" % (fname, after))
                at = acts[k + 2][0] + 1
    if at is None:
        fail("%s does not have the call %r" % (fname, after))
    # a branch over the insertion point, a try or with block, or a function other than fname that has the insertion
    # point in its body: the change would need more corrections
    for q, op, n in acts:
        if op in (0x99, 0x9d):
            frm = q + n
            to = frm + struct.unpack_from("<h", swf, q + 3)[0]
            if min(frm, to) < at < max(frm, to) or to == at:
                fail("a branch at 0x%x of the root actions crosses the insertion point in %s" % (q, fname))
        elif op in (0x8f, 0x94):
            fail("the root actions have a try or with block")
        elif op in (0x9b, 0x8e) and q != fq:
            e = q + n + struct.unpack_from("<H", swf, q + n - 2)[0]
            if q + n <= at < e:
                fail("the insertion point in %s is in the body of a function at 0x%x" % (fname, q))
    data = bytearray(swf[p:p + ln])
    struct.pack_into("<H", data, fq + fn - 2 - p, body_end - body + len(ins))
    data = tag(12, bytes(data[:at - p]) + ins + bytes(data[at - p:]))
    return bytearray(swf[:hp] + data + swf[p + ln:]), hp, len(data)


def patch_main_menu(swf, start):
    """The Enhancements item of the main menu and of the pause menu. The game opens the Video options menu only from the Options menu
    (a "Video" command from the main menu has no effect), so the item goes through the Options menu. The game makes
    the menu movie again for each menu (_global does not keep a value from one menu to the next), so the runtime
    keeps the state of this way: "$ENH.<op>.menu" (runtime/sing_enh.c; op "clear", "open", "back" or "get"; the reply
    is the state, "0" none, "1" the Enhancements page is requested, "2" the Enhancements page is open).
      - Root functions (a new DoAction tag after the tag of the menu script): EnhMenu(op) sends "$ENH.<op>.menu" and
        gives the reply (EnhMenuRecv gets it); ENH_OPEN_FN(event) is EnhMenu("open").
      - SetupMainMenu: EnhMenu("clear"), then a new item ENH_ITEM after the Options item,
        AddButtonCenter(ENH_ITEM, "Options", ENH_OPEN_FN). A click calls ENH_OPEN_FN, then sends "Options" to the game
        (ButtonPressed of the menu script).
      - SetupPauseMenu (the pause menu in a level): the same item after its Options item, with AddButtonLeft.
      - SetupOptionsMenu: with state "1", the Options menu sends ENH_COMMAND ("Video") at the next frame; the Video
        options menu then shows the Enhancements page and sets the state "2" (onLoad of enh_actions). With state "2"
        (the Enhancements page closed), the Options menu sets the state "0" and sends "PopMenu" at the next frame, so
        Back goes from the Enhancements page to the main menu or to the pause menu. The command waits for the next frame (onEnterFrame of
        a new empty clip EnhHop of the root) because the menu script is still in Initialize of the Options menu."""
    if b"\0" + ENH_OPEN_FN.encode("latin-1") + b"\0" in swf:
        fail("the movie already has the function %s (the input is already changed)" % ENH_OPEN_FN)

    def menu(op):
        """EnhMenu(op); the reply stays on the stack"""
        return a_push(op, 1, "EnhMenu") + A_CALLFUNC
    item = menu("clear") + A_POP + a_push(ENH_OPEN_FN, "Options", ENH_ITEM, 3, "AddButtonCenter") + A_CALLFUNC + A_POP
    swf, _, _ = root_insert(swf, start, "SetupMainMenu", item, ["Options", "$RVGame.RVUI3D.Options", 2, "AddButtonCenter"])
    # the pause menu in a level: the same item after its Options item (AddButtonLeft, the buttons of this menu)
    item = menu("clear") + A_POP + a_push(ENH_OPEN_FN, "Options", ENH_ITEM, 3, "AddButtonLeft") + A_CALLFUNC + A_POP
    swf, _, _ = root_insert(swf, start, "SetupPauseMenu", item, ["Options", "$RvGame.RVUI3D.Options", 2, "AddButtonLeft"])
    # function () { gfx.io.GameDelegate.call(this.enhCmd, []); this.removeMovieClip(); }
    hop = a_push(0) + A_INITARRAY + a_this_member("enhCmd") + a_push(2) + a_var("gfx") + a_push("io") + A_GETMEM
    hop += a_push("GameDelegate") + A_GETMEM + a_push("call") + A_CALLMETHOD + A_POP
    hop += a_push(0) + a_var("this") + a_push("removeMovieClip") + A_CALLMETHOD + A_POP
    # var m = EnhMenu("get"); if (m == "1" || m == "2") { var h = _root.createEmptyMovieClip("EnhHop",
    # _root.getNextHighestDepth()); if (m == "2") { h.enhCmd = "PopMenu"; EnhMenu("clear"); } else h.enhCmd = "Video";
    # h.onEnterFrame = <hop>; }
    body = a_push("h", 0) + a_var("_root") + a_push("getNextHighestDepth") + A_CALLMETHOD
    body += a_push("EnhHop", 2) + a_var("_root") + a_push("createEmptyMovieClip") + A_CALLMETHOD + A_DEFLOCAL
    body += a_ifelse(a_var("m") + a_push("2") + A_EQUALS2,
                     a_var("h") + a_push("enhCmd", "PopMenu") + A_SETMEM + menu("clear") + A_POP,
                     a_var("h") + a_push("enhCmd", ENH_COMMAND) + A_SETMEM)
    body += a_var("h") + a_push("onEnterFrame") + a_function("", [], hop) + A_SETMEM
    opts = a_push("m") + menu("get") + A_DEFLOCAL
    opts += a_var("m") + a_push("1") + A_EQUALS2 + a_var("m") + a_push("2") + A_EQUALS2 + A_OR + A_NOT + a_if(len(body)) + body
    swf, hp, ln = root_insert(swf, start, "SetupOptionsMenu", opts)
    # function EnhMenuRecv(s) { _root.enhR = s; }
    # function EnhMenu(op) { _root.enhR = ""; gfx.io.GameDelegate.call("Translate", ["$ENH." + op + ".menu"], _root,
    #                        "EnhMenuRecv"); return _root.enhR; }
    # function EnhMenuOpen(event) { EnhMenu("open"); }
    recv = a_var("_root") + a_push("enhR") + a_var("s") + A_SETMEM
    get = a_var("_root") + a_push("enhR", "") + A_SETMEM + a_push("EnhMenuRecv") + a_var("_root")
    get += a_push("$ENH.") + a_var("op") + A_ADD2 + a_push(".menu") + A_ADD2 + a_push(1) + A_INITARRAY
    get += a_delegate("Translate", 3) + a_var("_root") + a_push("enhR") + A_GETMEM + A_RETURN
    fns = a_function("EnhMenuRecv", ["s"], recv) + a_function("EnhMenu", ["op"], get)
    fns += a_function(ENH_OPEN_FN, ["event"], menu("open") + A_POP) + b"\0"
    return bytearray(swf[:hp + ln] + tag(12, fns) + swf[hp + ln:])


def main():
    if len(sys.argv) != 3:
        fail("usage: patch_ui.py <UI_SinglePlayer_SF.xxx> <output>")
    src = open(sys.argv[1], "rb").read()
    h = hashlib.sha256(src).hexdigest()
    if h != SUPPORTED:
        fail("%s is not the supported version of the file (SHA-256 %s)" % (sys.argv[1], h))
    img = uncompressed_image(src)
    pk = Package(img)
    if pk.pkgflags & PKG_STORE_COMPRESSED:
        fail("internal error: the uncompressed package has the StoreCompressed flag")
    movies = [e for e in pk.exports if e["name"] == MOVIE and e["onum"] == 0]
    if len(movies) != 1:
        fail("the package has no single export %s" % MOVIE)
    e = movies[0]
    o, size = e["off"], e["size"]
    if o + size > len(img):
        fail("the export %s ends after the end of the package" % MOVIE)
    # NetIndex, the RawData property tag (Name, Type, Size, ArrayIndex), the byte count, the movie
    ni, nm, nn, ty, tn, psize, aidx, count = struct.unpack_from("<iiiiiiii", img, o)
    if pk.names[nm] != "RawData" or pk.names[ty] != "ArrayProperty" or nn or tn or aidx or psize != count + 4:
        fail("the export %s does not start with the RawData array" % MOVIE)
    if 0x20 + count > size:
        fail("the RawData array of %s is larger than the export" % MOVIE)
    swf = bytes(img[o + 0x20:o + 0x20 + count])
    new = patch_swf(swf)
    data = img[o:o + 0x14] + struct.pack("<iii", len(new) + 4, 0, len(new)) + new + img[o + 0x20 + count:o + size]
    out = bytearray(img)
    struct.pack_into("<iI", out, e["size_at"], len(data), len(out))
    out += data
    check = Package(out)
    ce = [x for x in check.exports if x["name"] == MOVIE and x["onum"] == 0][0]
    if ce["off"] != len(img) or ce["size"] != len(data):
        fail("internal error: the export table entry was not changed")
    os.makedirs(os.path.dirname(os.path.abspath(sys.argv[2])), exist_ok=True)
    tmp = sys.argv[2] + ".tmp"
    with open(tmp, "wb") as f:
        f.write(out)
    os.replace(tmp, sys.argv[2])
    print("patch_ui.py: %s: %d bytes, movie %s %d -> %d bytes, %d new rows" % (sys.argv[2], len(out), MOVIE,
                                                                              len(swf), len(new), len(ROWS)))


if __name__ == "__main__":
    main()
