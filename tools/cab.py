"""Minimal MSZIP cabinet extractor: cab.py CAB OUTDIR [substring-filter]"""
import sys, struct, zlib, os
d = open(sys.argv[1], 'rb').read(); out = sys.argv[2]; flt = sys.argv[3] if len(sys.argv) > 3 else ''
_, _, cb, _, coff, _, _, _, nfold, nfile, flags = struct.unpack_from('<4sIIIIIBBHHH', d, 0)
o = 36; rf = rd = 0
if flags & 4:
    rh, rf, rd = struct.unpack_from('<HBB', d, 36); o = 40 + rh
folders = []
for k in range(nfold):
    folders.append(struct.unpack_from('<IHH', d, o)); o += 8 + rf
cache = {}
def folder(i):
    if i in cache: return cache[i]
    off, nblk, typ = folders[i]
    if typ & 0xF != 1: raise SystemExit('folder %d compression %d unsupported' % (i, typ))
    buf = bytearray(); p = off
    for _ in range(nblk):
        csum, cbd, cbu = struct.unpack_from('<IHH', d, p); p += 8 + rd
        blk = d[p:p + cbd]; p += cbd
        assert blk[:2] == b'CK', 'bad MSZIP block'
        z = zlib.decompressobj(-15, zdict=bytes(buf[-32768:]))
        u = z.decompress(blk[2:]); assert len(u) == cbu, (len(u), cbu)
        buf += u
    cache.clear(); cache[i] = buf; return buf
p = coff
for _ in range(nfile):
    size, uoff, fi, date, time, attr = struct.unpack_from('<IIHHHH', d, p); p += 16
    e = d.index(b'\0', p); name = d[p:e].decode('latin-1'); p = e + 1
    if flt and flt not in name: continue
    data = folder(fi)[uoff:uoff + size]
    open(os.path.join(out, os.path.basename(name.replace('\\', '/'))), 'wb').write(data)
    print(name, size)
