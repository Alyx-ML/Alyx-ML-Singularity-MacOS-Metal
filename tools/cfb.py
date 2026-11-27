"""Minimal OLE compound-file reader: writes every stream that starts with a CAB signature."""
import sys, struct, os
d = open(sys.argv[1], 'rb').read(); out = sys.argv[2]
ss = 1 << struct.unpack_from('<H', d, 30)[0]; mss = 1 << struct.unpack_from('<H', d, 32)[0]
ndifat_first = struct.unpack_from('<I', d, 68)[0]; ndifat = struct.unpack_from('<I', d, 72)[0]
dir_start = struct.unpack_from('<I', d, 48)[0]; mini_cut = struct.unpack_from('<I', d, 56)[0]
minifat_start = struct.unpack_from('<I', d, 60)[0]
sec = lambda n: d[(n + 1) * ss:(n + 2) * ss]
difat = list(struct.unpack_from('<109I', d, 76))
n = ndifat_first
for _ in range(ndifat):
    s = sec(n); difat += list(struct.unpack_from('<%dI' % (ss // 4 - 1), s)); n = struct.unpack_from('<I', s, ss - 4)[0]
fat = []
for f in difat:
    if f >= 0xFFFFFFFA: continue
    fat += list(struct.unpack_from('<%dI' % (ss // 4), sec(f)))
def chain(n):
    seen = 0
    while n < 0xFFFFFFFA:
        yield n; n = fat[n]; seen += 1
        if seen > len(fat): raise ValueError('loop')
def read(n): return b''.join(sec(k) for k in chain(n))
dirs = read(dir_start)
ents = []
for k in range(len(dirs) // 128):
    e = dirs[k * 128:(k + 1) * 128]
    nl = struct.unpack_from('<H', e, 64)[0]; t = e[66]
    start, size = struct.unpack_from('<IQ', e, 116)
    ents.append((t, start, size & 0xFFFFFFFF))
root = ents[0]; ministream = read(root[1]) if root[1] < 0xFFFFFFFA else b''
minifat = list(struct.unpack_from('<%dI' % (len(read(minifat_start)) // 4), read(minifat_start))) if minifat_start < 0xFFFFFFFA else []
def readmini(n, size):
    out = []; c = 0
    while n < 0xFFFFFFFA and c * mss < size: out.append(ministream[n * mss:(n + 1) * mss]); n = minifat[n]; c += 1
    return b''.join(out)[:size]
cnt = 0
for t, start, size in ents[1:]:
    if t != 2: continue
    data = read(start)[:size] if size >= mini_cut else readmini(start, size)
    if data[:4] == b'MSCF':
        p = os.path.join(out, 'cab%d.cab' % cnt); open(p, 'wb').write(data); print(p, size); cnt += 1
