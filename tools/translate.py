#!/usr/bin/env python3
"""Translate one PE32 module to C.

usage: translate.py IMAGE MODNAME OUTDIR [--base HEX] [--translated-dlls a.dll,b.dll] [--hooks FILE] [--jobs N]

--hooks FILE: lines "ADDRESS FUNCTION" (hexadecimal address; text after # is a comment). The translated code
calls the runtime function void FUNCTION(CPU *c) before the instruction at ADDRESS, with the registers in c.
Each address must be the start of an instruction in a translated function, or the translation stops.

Writes OUTDIR/code_NNN.c (the functions), OUTDIR/tables.c (function table, import slots, module
description) and OUTDIR/report.txt (counts and unsupported instructions). Discovery results are cached
in OUTDIR/discovery.pickle keyed by the image's SHA-256 and base.
"""
import argparse
import collections
import multiprocessing as mp
import os
import pickle
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pe32 import PE32          # noqa: E402
from discover import Discovery  # noqa: E402
import xlat                     # noqa: E402

PER_FILE = 300
_MOD = None

# The supported files: the GOG release of Singularity (Binaries folder) and the NVIDIA PhysX 2.8.3
# system software DLLs. The translation is correct only for these exact files, so any other file stops here.
SUPPORTED = {
    "singularity.exe": "8d438b6c0bd51ab8f24a6a2b6ac569ded6def84b20dc407357c4f78e97c0be1e",
    "binkw32.dll": "2ea39b01c3240f771f41750cf9e0f20ed2c4d1a68012f5f4edf9f51f5fa1376b",
    "ogg.dll": "9d7cde353868e768e2630d6c01a51864283c406bafec6668a775dcac5743a586",
    "vorbis.dll": "9946930fd3f2b080cd2fc11f03af02cafc4c1746abac78cd8bde8f187093fc67",
    "vorbisfile.dll": "2d0c4a54b5e269375ad8797cff557536d1f778481ab2ffcc3d398d3cf01568b1",
    "physxextensions.dll": "f501412f6185338c3faf572f52b6aaf6fce15ffb3495ed9609129649bf2b249f",
    "nxcooking.dll": "f207386e2b3fee396775b5d3055f0e72ba5506e63c7ccd2153ec8a3e0d22ea32",
    "physxloader.dll": "690f548b2340d79e72c2a0c1503697d03eb24c65870a730088da4db6abda69d5",
    "physxcore.dll": "361ab4c9d2609a6720e2b7193f4328495f74a552fc55474c94911d0f2c4d83ae",
    "physxcooking.dll": "9940194a8491006f0a29ebce252eb2d2ae2e8cfcaa1840fd3c44b6afad101961",
    "physxdevice.dll": "d87f3312358e8c6c053cc367535aae187eedf185ef58ecaf010412815533943f",
}


def scan_work(chunk):
    return [(a, xlat.eh_scan(_MOD, a)) for a in chunk]


def work(chunk):
    out = []
    unsupported = collections.Counter()
    refs, imports, hooked = set(), set(), set()
    for a in chunk:
        g = xlat.FuncGen(_MOD, a)
        out.append(g.gen())
        unsupported.update(g.unsupported)
        refs |= g.refs
        imports |= g.imports
        hooked |= g.hooked
    return out, unsupported, refs, imports, hooked


def write_if_changed(path, text):
    """Write text to path only when it differs, so that make recompiles only the changed files."""
    try:
        with open(path) as f:
            if f.read() == text:
                return
    except FileNotFoundError:
        pass
    with open(path, "w") as f:
        f.write(text)


def main():
    global _MOD
    ap = argparse.ArgumentParser()
    ap.add_argument("image")
    ap.add_argument("modname")
    ap.add_argument("outdir")
    ap.add_argument("--base", type=lambda s: int(s, 16))
    ap.add_argument("--translated-dlls", default="")
    ap.add_argument("--hooks", default=None)
    ap.add_argument("--jobs", type=int, default=os.cpu_count())
    a = ap.parse_args()
    t0 = time.time()
    img = PE32(a.image, a.base)
    want = SUPPORTED.get(a.modname.lower())
    if want is None:
        raise SystemExit("%s: this port does not support a module named %s" % (a.image, a.modname))
    if img.sha256 != want:
        raise SystemExit("%s is not the supported file (SHA-256 %s, expected %s). This port supports only the GOG "
                         "release of Singularity and the PhysX 2.8.3 system software DLLs." % (a.image, img.sha256, want))
    os.makedirs(a.outdir, exist_ok=True)
    cache = os.path.join(a.outdir, "discovery.pickle")
    key = (img.sha256, img.base, os.path.getmtime(os.path.join(os.path.dirname(os.path.abspath(__file__)), "discover.py")))
    disc = None
    if os.path.exists(cache):
        with open(cache, "rb") as f:
            k, disc = pickle.load(f)
        if k != key:
            disc = None
    if disc is None:
        d = Discovery(img, log=lambda s: print("  " + s, flush=True))
        funcs = d.run()
        disc = {"funcs": funcs, "tables": d.tables, "bad": d.bad}
        with open(cache, "wb") as f:
            pickle.dump((key, disc), f)
    funcs = disc["funcs"]
    print("%s: %d functions, %d jump tables (discovery %.1fs)" % (a.modname, len(funcs), len(disc["tables"]), time.time() - t0), flush=True)

    translated = {x.strip().lower() for x in a.translated_dlls.split(",") if x.strip()}
    _MOD = xlat.Module(img, funcs, disc["tables"], {}, translated)
    if a.hooks:
        with open(a.hooks) as f:
            for n, line in enumerate(f, 1):
                line = line.split("#", 1)[0].split()
                if not line:
                    continue
                if len(line) != 2 or not xlat.cident(line[1]) == line[1]:
                    raise SystemExit("%s:%d: expected ADDRESS FUNCTION" % (a.hooks, n))
                _MOD.hooks[int(line[0], 16)] = line[1]

    chunks = [funcs[k:k + PER_FILE] for k in range(0, len(funcs), PER_FILE)]
    ctx = mp.get_context("fork")
    # exception-handling owners and _setjmp3 thunks need the whole module's call graph
    ehcache = os.path.join(a.outdir, "eh.pickle")
    ekey = key + (os.path.getmtime(os.path.abspath(xlat.__file__)),)
    scan = None
    if os.path.exists(ehcache):
        with open(ehcache, "rb") as f:
            k, scan = pickle.load(f)
        if k != ekey:
            scan = None
    if scan is None:
        scan = {}
        with ctx.Pool(a.jobs) as pool:
            for part in pool.imap(scan_work, chunks):
                scan.update(part)
        with open(ehcache, "wb") as f:
            pickle.dump((ekey, scan), f)
    _MOD.eh_owners, _MOD.setjmp_funcs = xlat.eh_classify(scan)
    print("%s: %d exception-handling owners, %d setjmp thunks (%.1fs)" % (a.modname, len(_MOD.eh_owners), len(_MOD.setjmp_funcs), time.time() - t0), flush=True)
    for fn in os.listdir(a.outdir):
        if fn.startswith("code_") and fn.endswith(".c") and int(fn[5:-2]) >= len(chunks):
            os.remove(os.path.join(a.outdir, fn))
    unsupported = collections.Counter()
    all_imports = set()
    all_hooked = set()
    defined = set(funcs)
    with ctx.Pool(a.jobs) as pool:
        for n, (bodies, uns, refs, imps, hooked) in enumerate(pool.imap(work, chunks)):
            unsupported.update(uns)
            all_imports |= imps
            all_hooked |= hooked
            mine = set(chunks[n])
            ext = sorted(refs - mine)
            missing = [r for r in ext if r not in defined]
            if missing:
                raise SystemExit("internal error: reference to untranslated function 0x%x" % missing[0])
            text = ('#include "cpu.h"\n' +
                    "".join("void F_%08x(CPU *restrict c);\n" % r for r in sorted(refs | mine)) +
                    "".join("void %s(CPU *restrict c);\n" % t for t in sorted(imps)) +
                    "".join("void %s(CPU *c);\n" % h for h in sorted({h for _, h in hooked})) +
                    "\n" + "\n\n".join(bodies) + "\n")
            write_if_changed(os.path.join(a.outdir, "code_%03d.c" % n), text)
    missing = sorted(set(_MOD.hooks.items()) - all_hooked)
    if missing:
        raise SystemExit("%s: hook %s at 0x%x: the address is not an instruction of a translated function" % (
            a.hooks, missing[0][1], missing[0][0]))
    write_tables(a, img, funcs, translated)
    with open(os.path.join(a.outdir, "report.txt"), "w") as f:
        f.write("module %s sha256 %s base 0x%x\n" % (a.modname, img.sha256, img.base))
        f.write("functions %d\njump tables %d\nfiles %d\n" % (len(funcs), len(disc["tables"]), len(chunks)))
        f.write("functions whose body reaches undecodable bytes: %d\n" % len(disc["bad"]))
        for m, k in unsupported.most_common():
            f.write("unsupported %s %d\n" % (m, k))
    print("%s: translated in %.1fs; unsupported: %s" % (a.modname, time.time() - t0,
          ", ".join("%s:%d" % x for x in unsupported.most_common(40)) or "none"), flush=True)


def write_tables(a, img, funcs, translated):
    m = xlat.cident(a.modname)
    with open(os.path.join(a.outdir, "tables.c"), "w") as f:
        f.write('#include "cpu.h"\n#include "module.h"\n\n')
        f.write("".join("void F_%08x(CPU *restrict c);\n" % x for x in funcs))
        f.write("\nstatic const GFunc funcs[] = {\n")
        f.write("".join("    {0x%08xu, F_%08x},\n" % (x, x) for x in funcs))
        f.write("};\n\n")
        # every import slot of the module, translated DLLs included (those are bound to guest exports)
        thunks = sorted({xlat.thunk_name(d, s) for d, s in img.imports.values() if d not in translated})
        for t in thunks:
            f.write("void %s(CPU *restrict c);\n" % t)
        f.write("\nstatic const GImport imports[] = {\n")
        for slot, (d, s) in sorted(img.imports.items()):
            fn = "0" if d in translated else xlat.thunk_name(d, s)
            f.write('    {0x%08xu, "%s", "%s", %s},\n' % (slot, d, s, fn))
        f.write("    {0, 0, 0, 0}\n};\n\n")
        f.write("static const GImport delay_imports[] = {\n")
        for slot, (d, s) in sorted(img.delay_imports.items()):
            f.write('    {0x%08xu, "%s", "%s", 0},\n' % (slot, d, s))
        f.write("    {0, 0, 0, 0}\n};\n\n")
        f.write("static const GExport exports[] = {\n")
        for name, addr in sorted(img.exports.items()):
            f.write('    {"%s", 0, 0x%08xu},\n' % (name, addr))
        for o, addr in sorted(img.export_ordinals.items()):
            f.write('    {0, %d, 0x%08xu},\n' % (o, addr))
        f.write("    {0, 0, 0}\n};\n\n")
        f.write('const GModule mod_%s = {\n    "%s", "%s", 0x%08xu, 0x%08xu, 0x%08xu, 0x%08xu,\n'
                '    funcs, %d, imports, delay_imports, exports,\n};\n' % (
                    m, a.modname, img.sha256, img.base, img.preferred_base, img.span,
                    img.entry or 0, len(funcs)))
        # weak defaults: an import the runtime does not implement stops with its name
        for t in thunks:
            f.write('__attribute__((weak)) void %s(CPU *restrict c) { rt_unimpl(c, "%s"); }\n' % (t, t))


if __name__ == "__main__":
    main()
