"""Function discovery for a PE32 image.

Roots:
  * the entry point and the exports;
  * targets of base relocations that point into code. Relocated slots outside code sections are
    function pointers (vtables, callbacks, SEH and C++ EH tables). Relocated slots inside code are
    either instruction immediates (push offset fn, mov [esi], offset fn), which are roots, or jump
    table entries, which are labels inside the function that owns the table and are not roots;
  * direct call targets, found while decoding.

A function body is everything reachable from its entry through conditional jumps, direct jumps that
do not land on another function entry, and recovered jump tables. Code shared by two functions is
translated in both.
"""
import capstone as cs
from capstone import x86 as X

ENDS = {"ret", "retf", "jmp", "ud2", "hlt", "int3", "ljmp", "iretd", "int1"}
# instructions that user-mode compiler output never contains: decoding them means the bytes are data
JUNK = {"in", "out", "insb", "insd", "insw", "outsb", "outsd", "outsw", "arpl", "hlt", "iretd", "int1", "sti",
        "cli", "bound", "les", "lds", "into", "aam", "aad", "aaa", "aas", "daa", "das", "salc", "ljmp", "lcall",
        "retf", "sysenter", "lgdt", "sgdt", "sidt", "sldt", "lar", "lsl", "clts", "invd", "wbinvd", "getsec",
        "int", "bnd", "icebp", "xlatb", ".byte"}


def is_end(m):
    return m in ENDS or m.startswith("ret") or m.endswith(" ret")


class Discovery:
    def __init__(self, img, log=print):
        self.img = img
        self.log = log
        self.md = cs.Cs(cs.CS_ARCH_X86, cs.CS_MODE_32)
        self.md.detail = True
        self.strong = set()       # call targets, entry, exports, data-reloc targets
        self.weak = set()         # immediates in code, unexplained relocated code slots
        self.tables = {}          # jmp address -> (first slot address, [targets], index register, index of first slot)
        self.table_slots = set()  # relocated slots that are jump-table entries
        self.bad = {}             # function -> first undecodable address

    def decode(self, a):
        if not self.img.is_code(a):
            return None
        try:
            code = self.img.read(a, 16)
        except Exception:
            code = self.img.read(a, max(1, self.img.base + self.img.span - a))
        for i in self.md.disasm(code, a, 1):
            return i
        return None

    def neg_table(self, i, prev, seen):
        """neg idx ; jmp dword ptr [idx*4 + disp] (MSVC memmove "UnwindDown"): before the neg, a guard
        cmp idx, N with jb to the neg (or jae past it) keeps idx in 0..N-1, so the index of the jmp is
        -(N-1)..0 and the table is the N relocated slots that end at disp. Returns (address of the
        first slot, targets, index register, index of the first slot), or None when no guard is found."""
        m = i.operands[0].mem
        ng = prev[-2]
        by_end = {x.address + x.size: x for x in seen.values() if x is not None}
        for j in seen.values():
            if j is None or not j.group(cs.CS_GRP_JUMP) or j.operands[0].type != X.X86_OP_IMM:
                continue
            t = j.operands[0].imm & 0xFFFFFFFF
            if not ((j.mnemonic == "jb" and t == ng.address) or
                    (j.mnemonic == "jae" and j.address + j.size == ng.address)):
                continue
            p = by_end.get(j.address)
            if p is None or p.mnemonic != "cmp" or len(p.operands) != 2 or p.operands[0].type != X.X86_OP_REG \
                    or p.operands[1].type != X.X86_OP_IMM or p.operands[0].reg != m.index:
                continue
            n = p.operands[1].imm & 0xFFFFFFFF
            if not 1 <= n <= 256:
                continue
            ta = (m.disp - 4 * (n - 1)) & 0xFFFFFFFF
            tgts = []
            for k in range(n):
                a = ta + 4 * k
                if a not in self.img.reloc_slots or not self.img.is_code(self.img.u32(a)):
                    return None
                tgts.append(self.img.u32(a))
            return ta, tgts, m.index, -(n - 1)
        return None

    def jump_table(self, i, prev, seen):
        """jmp dword ptr [reg*4 + table]: the table's entries are consecutive relocated slots.
        Returns (address of the first slot, targets, index register, index of the first slot)."""
        op = i.operands[0]
        m = op.mem
        if op.type != X.X86_OP_MEM or m.base or not m.index or m.scale != 4 or m.segment:
            return None
        if len(prev) >= 2 and prev[-2].mnemonic == "neg" and prev[-2].operands[0].type == X.X86_OP_REG \
                and prev[-2].operands[0].reg == m.index:
            jt = self.neg_table(i, prev, seen)
            if jt is None:
                self.log("0x%x: negative-index jump table without a recovered guard" % i.address)
            return jt
        jt = self.sub_table(i, seen)
        if jt is not None:
            return jt
        ta = m.disp & 0xFFFFFFFF
        limit = None
        mask = None
        written = False
        # guard: cmp idx, N ; ja default (within the few preceding instructions)
        for p in reversed(prev[-8:]):
            if p.mnemonic == "cmp" and len(p.operands) == 2 and p.operands[0].type == X.X86_OP_REG \
                    and p.operands[1].type == X.X86_OP_IMM and p.operands[0].reg == m.index:
                limit = (p.operands[1].imm & 0xFFFFFFFF) + 1
                break
            if p.mnemonic == "movzx" and p.operands[0].type == X.X86_OP_REG and p.operands[0].reg == m.index:
                break  # two-level table: the byte index table bounds it; stop at the first non-reloc slot
            # guard: and idx, 2^k - 1 with no later write of idx (MSVC memcpy "CopyLeadUp": and eax, 3 after a test
            # that makes the index nonzero, so the slot of index 0 can be code)
            if not written and mask is None and p.mnemonic == "and" and len(p.operands) == 2 \
                    and p.operands[0].type == X.X86_OP_REG and p.operands[1].type == X.X86_OP_IMM \
                    and p.operands[0].reg == m.index:
                v = p.operands[1].imm & 0xFFFFFFFF
                if v < 256 and v & (v + 1) == 0:
                    mask = v
            if p.mnemonic not in ("cmp", "test") and len(p.operands) >= 1 and p.operands[0].type == X.X86_OP_REG \
                    and p.operands[0].reg == m.index:
                written = True
        # a cmp guard bounds the table by itself; an and guard alone gives the table of its indexes
        if limit is None and mask is not None:
            jt = self.mask_table(ta, mask, m.index)
            if jt is not None:
                return jt
        tgts = []
        a = ta
        while (limit is None or len(tgts) < limit) and a in self.img.reloc_slots and len(tgts) < 65536:
            t = self.img.u32(a)
            if not self.img.is_code(t):
                break
            tgts.append(t)
            a += 4
        if not tgts:
            return None
        return ta, tgts, m.index, 0

    def mask_table(self, ta, mask, index):
        """The table of jmp dword ptr [idx*4 + ta] after and idx, mask: indexes 0..mask. The first slots can be code
        (indexes that the code before the and excludes); from the first relocated code pointer to index mask every slot
        must be one. Returns (address of the first slot, targets, index register, index of the first slot) or None."""
        first = 0
        while first <= mask and not (ta + 4 * first in self.img.reloc_slots and self.img.is_code(self.img.u32(ta + 4 * first))):
            first += 1
        if first > mask:
            return None
        tgts = []
        for k in range(first, mask + 1):
            a = ta + 4 * k
            if a not in self.img.reloc_slots or not self.img.is_code(self.img.u32(a)):
                return None
            tgts.append(self.img.u32(a))
        return (ta + 4 * first) & 0xFFFFFFFF, tgts, index, first

    def sub_table(self, i, seen):
        """sub idx, K ; jb L ... L: jmp dword ptr [idx*4 + disp] (MSVC memcpy "ByteCopyUp", fewer than 4 bytes to a
        destination that is not 4-byte aligned): the jb is taken when idx was below K, so at the jmp idx is -K..-1 and
        the table is the K relocated slots that end at disp. Only when such jb instructions are the only known ways to
        the jmp (the instruction before it ends the flow). Returns (address of the first slot, targets, index register,
        index of the first slot) or None."""
        m = i.operands[0].mem
        by_end = {x.address + x.size: x for x in seen.values() if x is not None}
        fall = by_end.get(i.address)
        if fall is None or not is_end(fall.mnemonic):
            return None
        k = None
        for j in seen.values():
            if j is None or not j.group(cs.CS_GRP_JUMP) or j.operands[0].type != X.X86_OP_IMM \
                    or (j.operands[0].imm & 0xFFFFFFFF) != i.address:
                continue
            p = by_end.get(j.address)
            if j.mnemonic != "jb" or p is None or p.mnemonic != "sub" or len(p.operands) != 2 \
                    or p.operands[0].type != X.X86_OP_REG or p.operands[1].type != X.X86_OP_IMM \
                    or p.operands[0].reg != m.index:
                return None
            n = p.operands[1].imm & 0xFFFFFFFF
            if not 1 <= n <= 256 or (k is not None and k != n):
                return None
            k = n
        if k is None:
            return None
        ta = (m.disp - 4 * k) & 0xFFFFFFFF
        tgts = []
        for s in range(k):
            a = ta + 4 * s
            if a not in self.img.reloc_slots or not self.img.is_code(self.img.u32(a)):
                return None
            tgts.append(self.img.u32(a))
        return ta, tgts, m.index, -k

    def walk(self, entry, funcs_known, on_insn=None):
        """Decode the body of the function at entry. Returns (instructions sorted, call targets,
        code references). Direct jumps to known function entries are tail calls and not followed."""
        seen = {}
        work = [entry]
        calls, refs = set(), set()
        while work:
            a = work.pop()
            prev = []
            while a not in seen:
                i = self.decode(a)
                if i is None:
                    seen[a] = None
                    self.bad.setdefault(entry, a)
                    break
                seen[a] = i
                prev.append(i)
                m = i.mnemonic
                if m in JUNK or m.startswith("bnd") or i.size == 0:
                    self.bad.setdefault(entry, a)
                if not i.group(cs.CS_GRP_JUMP) and not i.group(cs.CS_GRP_CALL):
                    # a code address in an immediate (or a lea displacement) is a reference only if the
                    # instruction's bytes hold it as a relocated value; memory displacements are data
                    vals = {op.imm & 0xFFFFFFFF for op in i.operands if op.type == X.X86_OP_IMM}
                    if m == "lea":
                        vals |= {op.mem.disp & 0xFFFFFFFF for op in i.operands if op.type == X.X86_OP_MEM}
                    vals = {v for v in vals if self.img.is_code(v)}
                    if vals:
                        for s in range(i.address, i.address + i.size - 3):
                            if s in self.img.reloc_slots and self.img.u32(s) in vals:
                                refs.add(self.img.u32(s))
                if i.group(cs.CS_GRP_CALL):
                    op = i.operands[0]
                    if op.type == X.X86_OP_IMM:
                        calls.add(op.imm & 0xFFFFFFFF)
                elif i.group(cs.CS_GRP_JUMP):
                    op = i.operands[0]
                    if op.type == X.X86_OP_IMM:
                        t = op.imm & 0xFFFFFFFF
                        if m == "jmp" and t in funcs_known and t != entry:
                            pass  # tail call
                        elif self.img.is_code(t):
                            work.append(t)
                    elif m == "jmp" and op.type == X.X86_OP_MEM:
                        jt = self.jump_table(i, prev, seen)
                        if jt:
                            ta, tgts, idx, first = jt
                            self.tables[i.address] = jt
                            for k in range(len(tgts)):
                                self.table_slots.add(ta + 4 * k)
                            work.extend(tgts)
                if is_end(m):
                    break
                a = i.address + i.size
        ins = sorted((x for x in seen.values() if x is not None), key=lambda x: x.address)
        if on_insn:
            for x in ins:
                on_insn(x)
        return ins, calls, refs

    def run(self):
        img = self.img
        if img.entry:
            self.strong.add(img.entry)
        self.strong.update(v for v in img.exports.values() if img.is_code(v))
        self.strong.update(v for v in img.export_ordinals.values() if img.is_code(v))
        text_slots = []
        for s in sorted(img.reloc_slots):
            t = img.u32(s)
            if not img.is_code(t):
                continue
            if img.is_code(s):
                text_slots.append(s)
            else:
                self.strong.add(t)
        # delay-load stubs are reached through IAT slots that hold stub addresses
        for slot in img.delay_imports:
            t = img.u32(slot)
            if img.is_code(t):
                self.strong.add(t)

        done = set()
        rounds = 0
        while True:
            rounds += 1
            work = sorted((self.strong | self.weak) - done)
            if not work:
                # classify the relocated code slots that nothing explained yet
                extra = set()
                for s in text_slots:
                    if s in self.table_slots:
                        continue
                    t = img.u32(s)
                    if t not in self.strong and t not in self.weak:
                        extra.add(t)
                extra -= done
                if not extra:
                    break
                self.weak.update(extra)
                continue
            known = self.strong | self.weak
            for f in work:
                done.add(f)
                ins, calls, refs = self.walk(f, known)
                for t in calls:
                    if img.is_code(t):
                        self.strong.add(t)
                for t in refs:
                    self.weak.add(t)
            self.log("discovery round %d: %d functions" % (rounds, len(self.strong | self.weak)))
        # a root inside a recovered jump table is table data, not code
        spans = [(ta, ta + 4 * len(tg)) for ta, tg, _, _ in self.tables.values()]
        spans.sort()
        import bisect
        starts = [a for a, _ in spans]
        def in_table(x):
            k = bisect.bisect_right(starts, x) - 1
            return k >= 0 and spans[k][0] <= x < spans[k][1]
        # speculative roots whose body decodes into data are not functions
        self.weak = {x for x in self.weak if not in_table(x) and x not in self.bad}
        self.strong = {x for x in self.strong if not in_table(x)}
        return sorted(self.strong | self.weak)
