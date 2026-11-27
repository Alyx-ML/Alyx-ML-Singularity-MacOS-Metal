"""PE32 (32-bit Windows) image reader.

Loads an image into a flat byte array at a chosen base address. When the chosen base differs from the
preferred base, every HIGHLOW base relocation is applied, exactly as the Windows loader does, so the
translator decodes the same bytes that the runtime loader maps into guest memory.
"""
import hashlib
import struct


class PEError(Exception):
    pass


class PE32:
    def __init__(self, path, base=None):
        raw = open(path, "rb").read()
        self.path = path
        self.sha256 = hashlib.sha256(raw).hexdigest()
        if raw[:2] != b"MZ":
            raise PEError("%s: not an MZ executable" % path)
        pe = struct.unpack_from("<I", raw, 0x3C)[0]
        if raw[pe:pe + 4] != b"PE\0\0":
            raise PEError("%s: no PE signature" % path)
        machine, nsec = struct.unpack_from("<HH", raw, pe + 4)
        if machine != 0x14C:
            raise PEError("%s: machine 0x%x is not i386" % (path, machine))
        opt_size = struct.unpack_from("<H", raw, pe + 20)[0]
        self.characteristics = struct.unpack_from("<H", raw, pe + 22)[0]
        opt = pe + 24
        if struct.unpack_from("<H", raw, opt)[0] != 0x10B:
            raise PEError("%s: not a PE32 optional header" % path)
        self.entry_rva = struct.unpack_from("<I", raw, opt + 16)[0]
        self.preferred_base = struct.unpack_from("<I", raw, opt + 28)[0]
        self.size = struct.unpack_from("<I", raw, opt + 56)[0]
        self.headers_size = struct.unpack_from("<I", raw, opt + 60)[0]
        self.stack_reserve, self.stack_commit = struct.unpack_from("<II", raw, opt + 72)
        ndd = struct.unpack_from("<I", raw, opt + 92)[0]
        self.dirs = [struct.unpack_from("<II", raw, opt + 96 + 8 * k) for k in range(min(ndd, 16))]
        self.dirs += [(0, 0)] * (16 - len(self.dirs))
        self.base = self.preferred_base if base is None else base
        self.delta = (self.base - self.preferred_base) & 0xFFFFFFFF
        self.is_dll = bool(self.characteristics & 0x2000)

        # sections: (name, rva, vsize, raw offset, raw size, characteristics)
        self.sections = []
        for k in range(nsec):
            o = opt + opt_size + 40 * k
            name = raw[o:o + 8].rstrip(b"\0").decode("latin-1")
            vs, va, rs, ro = struct.unpack_from("<IIII", raw, o + 8)
            ch = struct.unpack_from("<I", raw, o + 36)[0]
            self.sections.append((name, va, vs or rs, ro, rs, ch))
        span = max([self.size] + [va + ((vs + 0xFFF) & ~0xFFF) for _, va, vs, _, _, _ in self.sections])
        self.span = (span + 0xFFF) & ~0xFFF
        self.mem = bytearray(self.span)
        self.mem[0:min(self.headers_size, len(raw))] = raw[0:min(self.headers_size, len(raw))]
        for name, va, vs, ro, rs, ch in self.sections:
            n = min(rs, vs)
            if n > 0:
                self.mem[va:va + n] = raw[ro:ro + n]

        self.relocs = self._relocs()
        if self.delta:
            for rva in self.relocs:
                v = struct.unpack_from("<I", self.mem, rva)[0]
                struct.pack_into("<I", self.mem, rva, (v + self.delta) & 0xFFFFFFFF)
        self.reloc_slots = {self.base + r for r in self.relocs}

        self.code_ranges = sorted((self.base + va, self.base + va + vs)
                                  for name, va, vs, ro, rs, ch in self.sections if ch & 0x20000000)
        self.entry = self.base + self.entry_rva if self.entry_rva else None
        self.imports = self._imports()            # IAT slot address -> (dll lower-case, name or "#ordinal")
        self.delay_imports = self._delay_imports()  # IAT slot address -> (dll, name)
        self.exports, self.export_ordinals = self._exports()

    # ---------------- memory ----------------
    def in_image(self, a):
        return self.base <= a < self.base + self.span

    def is_code(self, a):
        for lo, hi in self.code_ranges:
            if lo <= a < hi:
                return True
        return False

    def read(self, a, n):
        o = a - self.base
        if o < 0 or o + n > self.span:
            raise PEError("read outside image: 0x%x" % a)
        return bytes(self.mem[o:o + n])

    def u32(self, a):
        return struct.unpack_from("<I", self.mem, a - self.base)[0]

    def u16(self, a):
        return struct.unpack_from("<H", self.mem, a - self.base)[0]

    def cstr(self, a):
        o = a - self.base
        e = self.mem.index(b"\0", o)
        return self.mem[o:e].decode("latin-1")

    def section_of(self, a):
        for name, va, vs, ro, rs, ch in self.sections:
            if self.base + va <= a < self.base + va + vs:
                return name, ch
        return None, 0

    # ---------------- directories ----------------
    def _relocs(self):
        rva, size = self.dirs[5]
        out = []
        p, end = rva, rva + size
        while p + 8 <= end:
            page, bsz = struct.unpack_from("<II", self.mem, p)
            if bsz < 8:
                break
            for k in range((bsz - 8) // 2):
                e = struct.unpack_from("<H", self.mem, p + 8 + 2 * k)[0]
                t, off = e >> 12, e & 0xFFF
                if t == 3:
                    out.append(page + off)
                elif t != 0:
                    raise PEError("unsupported relocation type %d" % t)
            p += bsz
        return out

    def _imports(self):
        rva, size = self.dirs[1]
        out = {}
        if not rva:
            return out
        p = rva
        while True:
            ilt, ts, fwd, name, iat = struct.unpack_from("<5I", self.mem, p)
            if not name and not iat:
                break
            dll = self.cstr(self.base + name).lower()
            look = ilt or iat
            k = 0
            while True:
                e = struct.unpack_from("<I", self.mem, look + 4 * k)[0]
                if not e:
                    break
                if e & 0x80000000:
                    sym = "#%d" % (e & 0xFFFF)
                else:
                    # the ILT holds RVAs; relocation never touches them
                    sym = self.cstr(self.base + (e & 0x7FFFFFFF) + 2)
                out[self.base + iat + 4 * k] = (dll, sym)
                k += 1
            p += 20
        return out

    def _delay_imports(self):
        rva, size = self.dirs[13]
        out = {}
        if not rva:
            return out
        p = rva
        while True:
            attr, name, hmod, iat, ilt, biat, uiat, ts = struct.unpack_from("<8I", self.mem, p)
            if not name:
                break
            # attribute bit 0: RVAs; otherwise the fields are VAs (relative to the preferred base)
            rv = (lambda x: x) if attr & 1 else (lambda x: (x - self.preferred_base) & 0xFFFFFFFF)
            dll = self.cstr(self.base + rv(name)).lower()
            k = 0
            while True:
                e = struct.unpack_from("<I", self.mem, rv(ilt) + 4 * k)[0]
                if not e:
                    break
                sym = "#%d" % (e & 0xFFFF) if e & 0x80000000 else self.cstr(self.base + rv(e) + 2)
                out[self.base + rv(iat) + 4 * k] = (dll, sym)
                k += 1
            p += 32
        return out

    def _exports(self):
        rva, size = self.dirs[0]
        names, ords = {}, {}
        if not rva:
            return names, ords
        (chars, ts, ver, name, obase, nfun, nnames, afun, anames, aords) = struct.unpack_from("<IIIIIIIIII", self.mem, rva)
        funcs = [struct.unpack_from("<I", self.mem, afun + 4 * k)[0] for k in range(nfun)]
        for k in range(nfun):
            f = funcs[k]
            if f and not (rva <= f < rva + size):  # skip forwarders
                ords[obase + k] = self.base + f
        for k in range(nnames):
            n = struct.unpack_from("<I", self.mem, anames + 4 * k)[0]
            o = struct.unpack_from("<H", self.mem, aords + 2 * k)[0]
            f = funcs[o]
            if f and not (rva <= f < rva + size):
                names[self.cstr(self.base + n)] = self.base + f
        return names, ords
