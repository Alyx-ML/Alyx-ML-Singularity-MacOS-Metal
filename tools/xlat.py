"""x86 (32-bit) -> C translator for PE32 images.

Every guest function becomes `void F_<addr>(CPU *restrict c)`. Guest general registers and EFLAGS are C
locals inside a function; they are written back to the CPU state before every call and return and
reloaded after every call. Guest memory is the 4 GiB window at GBASE (runtime/cpu.h), so a guest
address `a` is the host address GBASE + a.

Calls keep the guest's own stack discipline: `call` pushes the guest return address and calls the
callee's C function; `ret n` pops it (and n bytes) and returns. Indirect calls and jumps go through
the runtime's guest-address -> function table (rt_call_ind).
"""
import struct
import capstone as cs
from capstone import x86 as X

R32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
R16 = {r[1:]: r for r in R32}
R8L = {"al": "eax", "cl": "ecx", "dl": "edx", "bl": "ebx"}
R8H = {"ah": "eax", "ch": "ecx", "dh": "edx", "bh": "ebx"}
UT = {1: "uint8_t", 2: "uint16_t", 4: "uint32_t", 8: "uint64_t"}
ST = {1: "int8_t", 2: "int16_t", 4: "int32_t", 8: "int64_t"}
MASK = {1: "0xFFu", 2: "0xFFFFu", 4: "0xFFFFFFFFu"}
SEG = {"es": "0x23u", "cs": "0x1Bu", "ss": "0x23u", "ds": "0x23u", "fs": "0x3Bu", "gs": "0x00u"}

CC = {"e": "zf", "ne": "!zf", "b": "cf", "ae": "!cf", "be": "(cf|zf)", "a": "(!cf&&!zf)",
      "l": "sf!=of", "ge": "sf==of", "le": "(zf||sf!=of)", "g": "(!zf&&sf==of)",
      "s": "sf", "ns": "!sf", "p": "pf", "np": "!pf", "o": "of", "no": "!of"}
CC_ALIAS = {"z": "e", "nz": "ne", "c": "b", "nae": "b", "nb": "ae", "nc": "ae", "na": "be",
            "nbe": "a", "nge": "l", "nl": "ge", "ng": "le", "nle": "g", "pe": "p", "po": "np"}

ENDS = ("ret", "retf", "jmp", "ud2", "hlt", "int3", "ljmp", "iretd")


class Unsupported(Exception):
    pass


def norm(m):
    """capstone spells 'rep ret' (the AMD branch-predictor idiom) with its prefix"""
    if m in ("repz ret", "rep ret", "repe ret", "bnd ret"):
        return "ret"
    if m in ("bnd jmp",):
        return "jmp"
    if m in ("bnd call",):
        return "call"
    return m


def cc_expr(c):
    c = CC_ALIAS.get(c, c)
    if c not in CC:
        raise Unsupported("condition " + c)
    return CC[c]


class Module:
    """What the translator needs to know about the module being translated."""

    def __init__(self, img, funcs, tables, native_dlls, translated_dlls):
        self.img = img
        self.funcs = set(funcs)
        self.tables = tables
        self.native_dlls = native_dlls          # dll name -> True if the runtime implements it natively
        self.translated_dlls = translated_dlls  # dll names that are translated guest modules
        self.md = cs.Cs(cs.CS_ARCH_X86, cs.CS_MODE_32)
        self.md.detail = True
        self.eh_owners = set()      # functions that run inside an RT_EH_OWNER wrapper
        self.setjmp_funcs = set()   # functions that are only "jmp [__imp__setjmp3]"
        self.setjmp_slots = {s for s, (d, n) in img.imports.items() if n == "_setjmp3"}
        self.hooks = {}             # instruction address -> runtime function called before the instruction

    def import_name(self, slot):
        """C thunk name for a call through an IAT slot of a natively implemented DLL, else None."""
        e = self.img.imports.get(slot)
        if not e:
            return None
        dll, sym = e
        if dll in self.translated_dlls:
            return None
        return thunk_name(dll, sym)


def cident(s):
    return "".join(ch if ch.isalnum() or ch == "_" else "_" for ch in s)


def thunk_name(dll, sym):
    d = dll[:-4] if dll.endswith(".dll") else dll
    return "I_%s_%s" % (cident(d.lower()), cident(sym))


def eh_scan(mod, addr):
    """(writes fs:[0], standard ebp prologue, direct call targets, is a _setjmp3 jump thunk)"""
    g = FuncGen.__new__(FuncGen)
    g.mod, g.img, g.addr = mod, mod.img, addr
    ins = g.collect()
    writes = False
    calls = set()
    for i in ins:
        m = norm(i.mnemonic)
        if m == "mov" and i.operands and i.operands[0].type == X.X86_OP_MEM:
            mm = i.operands[0].mem
            if mm.segment == X.X86_REG_FS and not mm.base and not mm.index and mm.disp == 0:
                writes = True
        if m == "call" and i.operands and i.operands[0].type == X.X86_OP_IMM:
            calls.add(i.operands[0].imm & 0xFFFFFFFF)
    first = [i for i in ins if i.address == addr]
    std = False
    if first:
        f = first[0]
        nxt = [i for i in ins if i.address == f.address + f.size]
        std = f.mnemonic == "push" and f.op_str == "ebp" and bool(nxt) and nxt[0].mnemonic == "mov" and nxt[0].op_str == "ebp, esp"
    sj = False
    if first and norm(first[0].mnemonic) == "jmp" and first[0].operands[0].type == X.X86_OP_MEM:
        op = first[0].operands[0].mem
        sj = not op.base and not op.index and (op.disp & 0xFFFFFFFF) in mod.setjmp_slots
    return writes, std, calls, sj


def eh_classify(scan):
    """scan: addr -> eh_scan result. Returns (owners, setjmp thunks).

    Owners install an SEH or C++ EH registration: they write fs:[0] themselves, or they call a prolog
    helper (__SEH_prolog4, __EH_prolog3...), which writes fs:[0] without an ebp frame of its own."""
    helpers = {a for a, (w, std, calls, sj) in scan.items() if w and not std}
    owners = set()
    for a, (w, std, calls, sj) in scan.items():
        if a in helpers:
            continue
        if w or (calls & helpers):
            owners.add(a)
    sjf = {a for a, r in scan.items() if r[3]}
    return owners, sjf


class FuncGen:
    def __init__(self, mod, addr):
        self.mod, self.img, self.addr = mod, mod.img, addr
        self.out = []
        self.refs = set()      # F_ functions referenced
        self.imports = set()   # I_ thunks referenced
        self.unsupported = {}
        self.ins = self.collect()
        self.addrs = {i.address for i in self.ins}
        self.labels = set()
        self.used = set()
        self.sj = 0            # _setjmp3 call sites (one host jump buffer each)
        self.hooked = set()    # (address, hook) pairs emitted in this function

    # ------------------------------------------------------------------ body
    def decode(self, a):
        if not self.img.is_code(a):
            return None
        try:
            code = self.img.read(a, 16)
        except Exception:
            code = self.img.read(a, self.img.base + self.img.span - a)
        for i in self.mod.md.disasm(code, a, 1):
            return i
        return None

    def collect(self):
        seen, work = {}, [self.addr]
        self.bad = set()
        while work:
            a = work.pop()
            while a not in seen:
                i = self.decode(a)
                seen[a] = i
                if i is None:
                    self.bad.add(a)
                    break
                m = norm(i.mnemonic)
                if i.group(cs.CS_GRP_JUMP):
                    op = i.operands[0]
                    if op.type == X.X86_OP_IMM:
                        t = op.imm & 0xFFFFFFFF
                        if not (m == "jmp" and t in self.mod.funcs and t != self.addr) and self.img.is_code(t):
                            if not (t in self.mod.funcs and t != self.addr and self.is_tailcc(t)):
                                work.append(t)
                    elif i.address in self.mod.tables:
                        work.extend(self.mod.tables[i.address][1])
                if m in ENDS or m.startswith("ret"):
                    break
                a = i.address + i.size
        return sorted((x for x in seen.values() if x is not None), key=lambda x: x.address)

    def is_tailcc(self, t):
        # a conditional jump to another function's entry is a conditional tail call only when that entry
        # is a strong root; the discovery pass stores only the set, so treat every entry other than our
        # own as a tail call target
        return True

    # ------------------------------------------------------------------ helpers
    def e(self, s):
        self.out.append("    " + s)

    def reg(self, name):
        if name in R32:
            self.used.add(name)
            return name
        raise Unsupported("reg " + name)

    def rn(self, r):
        return self.cur.reg_name(r)

    def mem_addr(self, op):
        m = op.mem
        parts = []
        if m.base:
            parts.append(self.reg(self.rn(m.base)))
        if m.index:
            ix = self.reg(self.rn(m.index))
            parts.append(ix if m.scale == 1 else "%s*%du" % (ix, m.scale))
        if m.disp or not parts:
            parts.append("0x%Xu" % (m.disp & 0xFFFFFFFF))
        a = " + ".join(parts)
        if m.segment == X.X86_REG_FS:
            return "(uint32_t)(c->fs_base + %s)" % a
        if m.segment == X.X86_REG_GS:
            raise Unsupported("gs segment")
        return "(uint32_t)(%s)" % a

    def rd(self, op, size=None):
        size = size or op.size
        if op.type == X.X86_OP_REG:
            n = self.rn(op.reg)
            if n in R32:
                return self.reg(n)
            if n in R16:
                return "(uint16_t)" + self.reg(R16[n])
            if n in R8L:
                return "(uint8_t)" + self.reg(R8L[n])
            if n in R8H:
                return "(uint8_t)(%s >> 8)" % self.reg(R8H[n])
            if n in SEG:
                return SEG[n]
            raise Unsupported("read reg " + n)
        if op.type == X.X86_OP_IMM:
            return "0x%Xu" % (op.imm & ((1 << (8 * size)) - 1))
        if op.type == X.X86_OP_MEM:
            return "rd%d%s(%s)" % (8 * size, self.shared(op, size), self.mem_addr(op))
        raise Unsupported("operand")

    def wr(self, op, v):
        if op.type == X.X86_OP_REG:
            n = self.rn(op.reg)
            if n in R32:
                return "%s = (uint32_t)(%s);" % (self.reg(n), v)
            if n in R16:
                r = self.reg(R16[n])
                return "%s = (%s & 0xFFFF0000u) | (uint16_t)(%s);" % (r, r, v)
            if n in R8L:
                r = self.reg(R8L[n])
                return "%s = (%s & 0xFFFFFF00u) | (uint8_t)(%s);" % (r, r, v)
            if n in R8H:
                r = self.reg(R8H[n])
                return "%s = (%s & 0xFFFF00FFu) | ((uint32_t)(uint8_t)(%s) << 8);" % (r, r, v)
            if n in SEG:
                return "(void)(%s);" % v
            raise Unsupported("write reg " + n)
        if op.type == X.X86_OP_MEM:
            return "wr%d%s(%s, (%s)(%s));" % (8 * op.size, self.shared(op, op.size), self.mem_addr(op), UT[op.size], v)
        raise Unsupported("write operand")

    def shared(self, op, size):
        # "s": the x86-ordered (TSO) accessor of runtime/cpu.h for memory that other threads can see. The
        # thread's own stack (esp-relative) and TEB (fs) use plain accesses.
        m = op.mem
        if size not in (1, 2, 4) or m.segment == X.X86_REG_FS:
            return ""
        if m.base and self.rn(m.base) == "esp":
            return ""
        return "s"

    def is_xmm(self, op):
        return op.type == X.X86_OP_REG and self.rn(op.reg).startswith("xmm")

    def is_mm(self, op):
        return op.type == X.X86_OP_REG and self.rn(op.reg).startswith("mm")

    def xmm(self, op):
        n = self.rn(op.reg)
        if not n.startswith("xmm"):
            raise Unsupported("xmm " + n)
        return "c->xmm[%s]" % n[3:]

    def szp(self, r, size):
        return "zf = ((%s) & %s) == 0; sf = ((%s) >> %d) & 1; pf = PF(%s);" % (r, MASK[size], r, 8 * size - 1, r)

    def sync_out(self):
        return " ".join("c->%s = %s;" % (r, r) for r in R32 if r in self.used)

    def sync_in(self):
        return " ".join("%s = c->%s;" % (r, r) for r in R32 if r in self.used)

    # Placeholders substituted after the body is generated (the used-register set is known only then)
    SO = "@SO@"
    SI = "@SI@"

    def push(self, v):
        self.used.add("esp")
        return "esp -= 4; wr32(esp, (uint32_t)(%s));" % v

    def call_fn(self, t):
        self.refs.add(t)
        return "F_%08x(c);" % t

    def tail(self, t):
        """C statement transferring control to address t as a tail call."""
        if t in self.mod.funcs:
            self.refs.add(t)
            return "%s TAILCALL(F_%08x(c));" % (self.SO, t)
        return "%s rt_jump(c, 0x%xu); return;" % (self.SO, t)

    # ------------------------------------------------------------------ generation
    def gen(self):
        body = []
        self.out = body
        for i in self.ins:
            if i.group(cs.CS_GRP_JUMP) and i.operands:
                op = i.operands[0]
                if op.type == X.X86_OP_IMM and (op.imm & 0xFFFFFFFF) in self.addrs:
                    self.labels.add(op.imm & 0xFFFFFFFF)
                if i.address in self.mod.tables:
                    for t in self.mod.tables[i.address][1]:
                        if t in self.addrs:
                            self.labels.add(t)
        for k, i in enumerate(self.ins):
            nx = self.ins[k + 1].address if k + 1 < len(self.ins) else None
            ft = i.address + i.size
            if not self.ends(i) and nx != ft and ft in self.addrs:
                self.labels.add(ft)
        if self.addr not in self.addrs:
            # entry undecodable
            body.append("    rt_bad_code(c, 0x%xu); return;" % self.addr)
        elif self.ins[0].address != self.addr:
            # blocks are emitted in address order; a block below the entry (a jump back to code before
            # the entry, such as the __security_check_cookie failure path) must not run first
            self.labels.add(self.addr)
            body.append("    goto L_%x;" % self.addr)
        last = None
        for i in self.ins:
            if last is not None and not self.ends(last) and i.address != last.address + last.size:
                ft = last.address + last.size
                self.e("goto L_%x;" % ft if ft in self.addrs else self.tail_or_bad(ft))
            self.cur = i
            if i.address in self.labels:
                body.append("L_%x:;" % i.address)
            h = self.mod.hooks.get(i.address)
            if h:
                # the hook gets the complete register state in c and can change it; the flags are not passed
                self.e("%s %s(c); %s" % (self.SO, h, self.SI))
                self.hooked.add((i.address, h))
            try:
                self.insn(i)
            except Unsupported as ex:
                self.e("%s rt_unsupported(c, 0x%xu, \"%s %s\"); return; /* %s */" % (
                    self.SO, i.address, i.mnemonic, i.op_str.replace('"', ""), ex))
                self.unsupported[i.mnemonic] = self.unsupported.get(i.mnemonic, 0) + 1
            last = i
        if last is not None and not self.ends(last):
            self.e(self.tail_or_bad(last.address + last.size))
        so, si = self.sync_out(), self.sync_in()
        owner = self.addr in self.mod.eh_owners
        if owner:
            head = ["__attribute__((noinline)) static void B_%08x(CPU *restrict c) {" % self.addr]
        else:
            head = ["void F_%08x(CPU *restrict c) {" % self.addr]
        regs = [r for r in R32 if r in self.used]
        if regs:
            head.append("    uint32_t %s;" % ", ".join("%s = c->%s" % (r, r) for r in regs))
        head.append("    uint32_t cf = 0, zf = 0, sf = 0, of = 0, pf = 0, df = 0; (void)cf; (void)zf; (void)sf; (void)of; (void)pf; (void)df;")
        if self.sj:
            head.append("    jmp_buf %s;" % ", ".join("sjb_%d" % k for k in range(self.sj)))
        tail = ["}"]
        if owner:
            tail.append("void F_%08x(CPU *restrict c) { RT_EH_OWNER(c, B_%08x); }" % (self.addr, self.addr))
        text = "\n".join(head + body + tail)
        return text.replace(self.SO, so).replace(self.SI, si)

    def tail_or_bad(self, t):
        if t in self.bad or not self.img.is_code(t):
            return "%s rt_bad_code(c, 0x%xu); return;" % (self.SO, t)
        return self.tail(t)

    @staticmethod
    def ends(i):
        m = norm(i.mnemonic)
        return m in ENDS or m.startswith("ret")

    # ------------------------------------------------------------------ instructions
    def insn(self, i):
        m, ops = norm(i.mnemonic), i.operands
        nxt = i.address + i.size
        e = self.e
        if i.bytes[0] == 0x9B and len(i.bytes) > 1 or (any(0xD8 <= b <= 0xDF for b in self.opcode_bytes(i)[:1])):
            if self.x87(i):
                return
        if m in ("nop", "fnop", "prefetcht0", "prefetcht1", "prefetcht2", "prefetchnta", "prefetch", "prefetchw",
                 "pause", "lfence", "emms", "femms", "wait", "fwait") or m.startswith("nop"):
            return
        if m in ("mfence", "sfence"):
            e("__atomic_thread_fence(__ATOMIC_SEQ_CST);")
            return
        if m == "cld":
            e("df = 0;")
            return
        if m == "std":
            e("df = 1;")
            return
        if m == "mov":
            e(self.wr(ops[0], self.rd(ops[1], ops[0].size)))
            return
        if m == "movzx":
            e(self.wr(ops[0], "(uint32_t)" + self.rd(ops[1])))
            return
        if m == "movsx":
            e(self.wr(ops[0], "(uint32_t)(int32_t)(%s)%s" % (ST[ops[1].size], self.rd(ops[1]))))
            return
        if m == "lea":
            e(self.wr(ops[0], self.mem_addr(ops[1])))
            return
        if m == "push":
            # the operand is read before esp is decremented (push esp, push [esp+x] semantics)
            if ops[0].size == 2 and ops[0].type != X.X86_OP_IMM:
                self.used.add("esp")
                e("{ uint16_t v = %s; esp -= 2; wr16(esp, v); }" % self.rd(ops[0]))
            else:
                v = self.rd(ops[0], 4)
                if ops[0].type != X.X86_OP_IMM and "esp" in v:
                    self.used.add("esp")
                    e("{ uint32_t v = %s; esp -= 4; wr32(esp, v); }" % v)
                else:
                    e(self.push(v))
            return
        if m == "pop":
            self.used.add("esp")
            if ops[0].type == X.X86_OP_MEM:
                # the address is computed after esp is incremented (pop [esp+x] semantics)
                e("{ uint32_t v = rd32(esp); esp += 4; %s }" % self.wr(ops[0], "v"))
            elif ops[0].size == 2:
                e("{ uint32_t v = rd16(esp); esp += 2; %s }" % self.wr(ops[0], "v"))
            else:
                e("{ uint32_t v = rd32(esp); esp += 4; %s }" % self.wr(ops[0], "v"))
            return
        if m == "pushal":
            self.used.update(R32)
            e("{ uint32_t t = esp; esp -= 32; wr32(esp+28, eax); wr32(esp+24, ecx); wr32(esp+20, edx); wr32(esp+16, ebx);"
              " wr32(esp+12, t); wr32(esp+8, ebp); wr32(esp+4, esi); wr32(esp, edi); }")
            return
        if m == "popal":
            self.used.update(R32)
            e("{ edi = rd32(esp); esi = rd32(esp+4); ebp = rd32(esp+8); ebx = rd32(esp+16); edx = rd32(esp+20);"
              " ecx = rd32(esp+24); eax = rd32(esp+28); esp += 32; }")
            return
        if m == "leave":
            self.used.update(("esp", "ebp"))
            e("esp = ebp; ebp = rd32(esp); esp += 4;")
            return
        if m == "enter":
            sz, lvl = ops[0].imm, ops[1].imm & 31
            self.used.update(("esp", "ebp"))
            if lvl:
                raise Unsupported("enter with nesting level")
            e("esp -= 4; wr32(esp, ebp); ebp = esp; esp -= %du;" % sz)
            return
        if m.startswith("ret"):
            n = ops[0].imm if ops else 0
            self.used.add("esp")
            e("esp += %du; %s return;" % (4 + n, self.SO))
            return
        if m == "cdq":
            e("%s = (int32_t)%s < 0 ? 0xFFFFFFFFu : 0;" % (self.reg("edx"), self.reg("eax")))
            return
        if m == "cwde":
            e("eax = (uint32_t)(int32_t)(int16_t)%s;" % self.reg("eax"))
            return
        if m == "cbw":
            e("eax = (%s & 0xFFFF0000u) | (uint16_t)(int16_t)(int8_t)eax;" % self.reg("eax"))
            return
        if m == "cwd":
            self.reg("eax")
            e("%s = (edx & 0xFFFF0000u) | (((int16_t)eax < 0) ? 0xFFFFu : 0);" % self.reg("edx"))
            return
        if m in ("int3", "ud2", "hlt", "int", "int1", "into"):
            e("%s rt_trap(c, 0x%xu, \"%s\"); return;" % (self.SO, i.address, m))
            return
        if m in ("add", "sub", "cmp", "and", "or", "xor", "test", "adc", "sbb"):
            return self.alu(m, ops)
        if m in ("inc", "dec", "neg", "not"):
            return self.unary(m, ops[0])
        if m in ("shl", "sal", "shr", "sar"):
            return self.shift(m, ops)
        if m in ("rol", "ror", "rcl", "rcr"):
            return self.rotate(m, ops)
        if m in ("imul", "mul", "div", "idiv"):
            return self.muldiv(m, ops, i)
        if m == "call":
            return self.call(i, ops[0], nxt)
        if m == "jmp":
            return self.jmp(i, ops[0])
        if m in ("jecxz", "jcxz"):
            t = ops[0].imm & 0xFFFFFFFF
            cond = "%s == 0" % self.reg("ecx") if m == "jecxz" else "(uint16_t)%s == 0" % self.reg("ecx")
            e("if (%s) %s" % (cond, self.jtarget(t)))
            return
        if m in ("loop", "loope", "loopne"):
            t = ops[0].imm & 0xFFFFFFFF
            ecx = self.reg("ecx")
            extra = {"loop": "", "loope": " && zf", "loopne": " && !zf"}[m]
            e("if (--%s != 0%s) %s" % (ecx, extra, self.jtarget(t)))
            return
        if m.startswith("j"):
            t = ops[0].imm & 0xFFFFFFFF
            e("if (%s) %s" % (cc_expr(m[1:]), self.jtarget(t)))
            return
        if m.startswith("set"):
            e(self.wr(ops[0], "(%s) ? 1u : 0u" % cc_expr(m[3:])))
            return
        if m.startswith("cmov"):
            src = self.rd(ops[1])
            e("if (%s) { %s }" % (cc_expr(m[4:]), self.wr(ops[0], src)))
            return
        if self.strop(i, m, ops):
            return
        if self.misc(i, m, ops):
            return
        if self.sse(i, m, ops):
            return
        raise Unsupported(m)

    def opcode_bytes(self, i):
        b = list(i.bytes)
        k = 0
        while k < len(b) and b[k] in (0x9B, 0x66, 0x67, 0xF2, 0xF3, 0xF0, 0x26, 0x2E, 0x36, 0x3E, 0x64, 0x65):
            k += 1
        return b[k:]

    def jtarget(self, t):
        if t in self.addrs:
            return "goto L_%x;" % t
        return "{ %s }" % self.tail_or_bad(t)

    def alu(self, m, ops):
        d, s = ops
        n = d.size
        sign = 8 * n - 1
        M_ = MASK[n]
        if m in ("xor", "sub") and d.type == X.X86_OP_REG and s.type == X.X86_OP_REG and d.reg == s.reg:
            self.e(self.wr(d, "0") + " zf = 1; sf = 0; cf = 0; of = 0; pf = 1;")
            return
        a, b = self.rd(d), self.rd(s, n)
        if s.type == X.X86_OP_IMM:
            b = "0x%Xu" % (s.imm & ((1 << (8 * n)) - 1))
        st = ["uint32_t a = %s, b = %s, r;" % (a, b)]
        if m == "add":
            st.append("r = (a + b) & %s; cf = r < a;" % M_)
            st.append("of = (((a ^ r) & (b ^ r)) >> %d) & 1;" % sign)
        elif m == "adc":
            st.append("uint64_t w = (uint64_t)a + b + cf; r = (uint32_t)w & %s; cf = (w >> %d) & 1;" % (M_, 8 * n))
            st.append("of = (((a ^ r) & (b ^ r)) >> %d) & 1;" % sign)
        elif m in ("sub", "cmp"):
            st.append("r = (a - b) & %s; cf = a < b;" % M_)
            st.append("of = (((a ^ b) & (a ^ r)) >> %d) & 1;" % sign)
        elif m == "sbb":
            st.append("uint64_t w = (uint64_t)a - b - cf; r = (uint32_t)w & %s; cf = (uint64_t)a < (uint64_t)b + cf;" % M_)
            st.append("of = (((a ^ b) & (a ^ r)) >> %d) & 1;" % sign)
        else:
            op = {"and": "&", "test": "&", "or": "|", "xor": "^"}[m]
            st.append("r = a %s b; cf = 0; of = 0;" % op)
        st.append(self.szp("r", n))
        if m not in ("cmp", "test"):
            if "lock" in self.cur.mnemonic:
                raise Unsupported("lock alu")
            st.append(self.wr(d, "r"))
        self.e("{ " + " ".join(st) + " }")

    def unary(self, m, d):
        n = d.size
        sign = 8 * n - 1
        M_ = MASK[n]
        a = self.rd(d)
        if m == "not":
            self.e(self.wr(d, "~%s" % a))
            return
        if m == "inc":
            body = "r = (a + 1) & %s; of = r == (1u << %d);" % (M_, sign)
        elif m == "dec":
            body = "r = (a - 1) & %s; of = a == (1u << %d);" % (M_, sign)
        else:
            body = "r = (0u - a) & %s; cf = a != 0; of = a == (1u << %d);" % (M_, sign)
        self.e("{ uint32_t a = %s, r; %s %s %s }" % (a, body, self.szp("r", n), self.wr(d, "r")))

    def count(self, ops):
        if len(ops) == 1:
            return "1u"
        if ops[1].type == X.X86_OP_IMM:
            return "%du" % (ops[1].imm & 31)
        return "(%s & 31u)" % self.reg("ecx")

    def shift(self, m, ops):
        d = ops[0]
        n = d.size
        bits = 8 * n
        M_ = MASK[n]
        cnt = self.count(ops)
        a = self.rd(d)
        if m in ("shl", "sal"):
            body = ("r = (uint32_t)(((uint64_t)a << k) & %s); cf = k <= %d ? (uint32_t)(((uint64_t)a >> (%d - k)) & 1) : 0;"
                    " of = ((r >> %d) & 1) ^ cf;" % (M_, bits, bits, bits - 1))
        elif m == "shr":
            body = "r = (uint32_t)((uint64_t)a >> k); cf = (uint32_t)(((uint64_t)a >> (k - 1)) & 1); of = (a >> %d) & 1;" % (bits - 1)
        else:
            body = ("int64_t sa = (%s)a; r = (uint32_t)(sa >> (k > %d ? %d : k)) & %s; cf = (uint32_t)((sa >> (k - 1 > %d ? %d : k - 1)) & 1); of = 0;"
                    % (ST[n], bits - 1, bits - 1, M_, bits - 1, bits - 1))
        self.e("{ uint32_t k = %s; if (k) { uint32_t a = %s, r; %s %s %s } }" % (cnt, a, body, self.szp("r", n), self.wr(d, "r")))

    def rotate(self, m, ops):
        d = ops[0]
        n = 8 * d.size
        cnt = self.count(ops)
        a = self.rd(d)
        M_ = MASK[d.size]
        if m in ("rol", "ror"):
            if m == "rol":
                ex = "(uint32_t)(((a << k) | (a >> (%d - k))) & %s)" % (n, M_)
                fl = "cf = r & 1; of = ((r >> %d) & 1) ^ cf;" % (n - 1)
            else:
                ex = "(uint32_t)(((a >> k) | (a << (%d - k))) & %s)" % (n, M_)
                fl = "cf = (r >> %d) & 1; of = cf ^ ((r >> %d) & 1);" % (n - 1, n - 2)
            self.e("{ uint32_t k = %s %% %du; uint32_t a = %s; if (%s) { uint32_t r = a; if (k) r = %s; %s %s } }"
                   % (cnt, n, a, cnt, ex, fl, self.wr(d, "r")))
        else:
            # rotate through carry, one bit at a time over (count mod n+1)
            step = ("{ uint32_t o = (a >> %d) & 1; a = ((a << 1) | cf) & %s; cf = o; }" % (n - 1, M_)) if m == "rcl" else \
                   ("{ uint32_t o = a & 1; a = (a >> 1) | (cf << %d); cf = o; }" % (n - 1))
            self.e("{ uint32_t k = %s %% %du; uint32_t a = %s; if (k) { while (k--) %s of = %s; %s } }"
                   % (cnt, n + 1, a, step,
                      ("((a >> %d) & 1) ^ cf" % (n - 1)) if m == "rcl" else ("((a >> %d) ^ (a >> %d)) & 1" % (n - 1, n - 2)),
                      self.wr(d, "a")))

    def muldiv(self, m, ops, i):
        e = self.e
        if m == "imul" and len(ops) >= 2:
            d = ops[0]
            n = d.size
            if len(ops) == 3:
                a, b = self.rd(ops[1]), "0x%Xu" % (ops[2].imm & ((1 << (8 * n)) - 1))
            else:
                a, b = self.rd(d), self.rd(ops[1], n)
            e("{ int64_t p = (int64_t)(%s)%s * (int64_t)(%s)%s; uint32_t r = (uint32_t)p & %s; "
              "cf = of = p != (int64_t)(%s)r; %s %s }" % (ST[n], a, ST[n], b, MASK[n], ST[n], self.szp("r", n), self.wr(d, "r")))
            return
        s = ops[0]
        n = s.size
        v = self.rd(s)
        eax, edx = self.reg("eax"), None
        if n != 1:
            edx = self.reg("edx")
        if m == "mul":
            if n == 1:
                e("{ uint32_t p = (uint32_t)(uint8_t)eax * (uint8_t)%s; eax = (eax & 0xFFFF0000u) | (p & 0xFFFFu); cf = of = (p >> 8) != 0; zf = (p & 0xFF) == 0; sf = (p >> 7) & 1; }" % v)
            elif n == 2:
                e("{ uint32_t p = (uint32_t)(uint16_t)eax * (uint16_t)%s; eax = (eax & 0xFFFF0000u) | (p & 0xFFFFu); edx = (edx & 0xFFFF0000u) | (p >> 16); cf = of = (p >> 16) != 0; }" % v)
            else:
                e("{ uint64_t p = (uint64_t)eax * %s; eax = (uint32_t)p; edx = (uint32_t)(p >> 32); cf = of = edx != 0; zf = eax == 0; sf = eax >> 31; }" % v)
        elif m == "imul":
            if n == 1:
                e("{ int32_t p = (int32_t)(int8_t)eax * (int8_t)%s; eax = (eax & 0xFFFF0000u) | ((uint32_t)p & 0xFFFFu); cf = of = p != (int8_t)p; }" % v)
            elif n == 2:
                e("{ int32_t p = (int32_t)(int16_t)eax * (int16_t)%s; eax = (eax & 0xFFFF0000u) | ((uint32_t)p & 0xFFFFu); edx = (edx & 0xFFFF0000u) | (((uint32_t)p >> 16) & 0xFFFFu); cf = of = p != (int16_t)p; }" % v)
            else:
                e("{ int64_t p = (int64_t)(int32_t)eax * (int32_t)%s; eax = (uint32_t)p; edx = (uint32_t)((uint64_t)p >> 32); cf = of = p != (int32_t)eax; zf = eax == 0; sf = eax >> 31; }" % v)
        elif m == "div":
            fault = "{ %s rt_div_fault(c, 0x%xu); return; }" % (self.SO, i.address)
            if n == 1:
                e("{ uint32_t nn = (uint16_t)eax, dd = (uint8_t)%s; if (!dd || nn / dd > 0xFF) %s eax = (eax & 0xFFFF0000u) | ((nn %% dd) << 8) | (nn / dd); }" % (v, fault))
            elif n == 2:
                e("{ uint32_t nn = ((edx & 0xFFFFu) << 16) | (uint16_t)eax, dd = (uint16_t)%s; if (!dd || nn / dd > 0xFFFF) %s eax = (eax & 0xFFFF0000u) | (nn / dd); edx = (edx & 0xFFFF0000u) | (nn %% dd); }" % (v, fault))
            else:
                e("{ uint64_t nn = ((uint64_t)edx << 32) | eax; uint32_t dd = %s; if (!dd || nn / dd > 0xFFFFFFFFull) %s eax = (uint32_t)(nn / dd); edx = (uint32_t)(nn %% dd); }" % (v, fault))
        else:
            fault = "{ %s rt_div_fault(c, 0x%xu); return; }" % (self.SO, i.address)
            if n == 1:
                e("{ int32_t nn = (int16_t)eax, dd = (int8_t)%s; if (!dd || nn / dd > 127 || nn / dd < -128) %s eax = (eax & 0xFFFF0000u) | (((uint32_t)(nn %% dd) & 0xFF) << 8) | ((uint32_t)(nn / dd) & 0xFF); }" % (v, fault))
            elif n == 2:
                e("{ int32_t nn = (int32_t)(((edx & 0xFFFFu) << 16) | (uint16_t)eax), dd = (int16_t)%s; if (!dd || nn / dd > 32767 || nn / dd < -32768) %s eax = (eax & 0xFFFF0000u) | ((uint32_t)(nn / dd) & 0xFFFFu); edx = (edx & 0xFFFF0000u) | ((uint32_t)(nn %% dd) & 0xFFFFu); }" % (v, fault))
            else:
                e("{ int64_t nn = (int64_t)(((uint64_t)edx << 32) | eax); int64_t dd = (int32_t)%s; if (!dd || (nn == INT64_MIN && dd == -1) || nn / dd > INT32_MAX || nn / dd < INT32_MIN) %s eax = (uint32_t)(int32_t)(nn / dd); edx = (uint32_t)(int32_t)(nn %% dd); }" % (v, fault))

    def call(self, i, op, nxt):
        e = self.e
        self.used.add("esp")
        if op.type == X.X86_OP_IMM:
            t = op.imm & 0xFFFFFFFF
            if t == nxt:   # call $+5 ; pop reg  (get EIP)
                e(self.push("0x%xu" % nxt))
                return
            if t in self.mod.setjmp_funcs:
                e(self.setjmp_call(nxt))
                return
            if t in self.mod.funcs:
                e("%s %s %s %s" % (self.push("0x%xu" % nxt), self.SO, self.call_fn(t), self.SI))
            else:
                e("%s %s rt_call(c, 0x%xu); %s" % (self.push("0x%xu" % nxt), self.SO, t, self.SI))
            return
        if op.type == X.X86_OP_MEM and not op.mem.base and not op.mem.index and op.mem.segment == 0:
            slot = op.mem.disp & 0xFFFFFFFF
            if slot in self.mod.setjmp_slots:
                e(self.setjmp_call(nxt))
                return
            nm = self.mod.import_name(slot)
            if nm:
                self.imports.add(nm)
                e("%s %s %s(c); %s" % (self.push("0x%xu" % nxt), self.SO, nm, self.SI))
                return
        e("{ uint32_t t = %s; %s %s rt_call_ind(c, t); %s }" % (self.rd(op, 4), self.push("0x%xu" % nxt), self.SO, self.SI))

    def setjmp_call(self, nxt):
        """call _setjmp3: the host jump buffer lives in this function's frame; a longjmp to it resumes
        here with the guest registers already restored in c."""
        k = self.sj
        self.sj += 1
        return "%s %s if (!_setjmp(sjb_%d)) rt_setjmp3(c, &sjb_%d); %s" % (self.push("0x%xu" % nxt), self.SO, k, k, self.SI)

    def jmp(self, i, op):
        e = self.e
        if op.type == X.X86_OP_IMM:
            t = op.imm & 0xFFFFFFFF
            e(self.jtarget(t) if t in self.addrs else self.tail_or_bad(t))
            return
        if i.address in self.mod.tables:
            ta, tgts, idx, first = self.mod.tables[i.address]
            ix = self.reg(self.rn(idx))
            cases = " ".join("case 0x%xu: goto L_%x;" % ((first + k) & 0xFFFFFFFF, t) for k, t in enumerate(tgts) if t in self.addrs)
            e("switch (%s) { %s default: %s rt_bad_switch(c, 0x%xu, %s); return; }" % (ix, cases, self.SO, i.address, ix))
            return
        if op.type == X.X86_OP_MEM and not op.mem.base and not op.mem.index and op.mem.segment == 0:
            nm = self.mod.import_name(op.mem.disp & 0xFFFFFFFF)
            if nm:
                self.imports.add(nm)
                e("%s %s(c); return;" % (self.SO, nm))
                return
        e("{ uint32_t t = %s; %s rt_jump_ind(c, t); return; }" % (self.rd(op, 4), self.SO))

    # ------------------------------------------------------------------ strings
    def strop(self, i, m, ops):
        import re
        mm = re.match(r"^(rep |repe |repne |repz |repnz )?(movs|stos|lods|scas|cmps)([bwd])$", m)
        if not mm:
            return False
        if any(self.is_xmm(o) for o in ops):
            return False  # SSE2 movsd / cmpsd
        rep, op, w = mm.group(1), mm.group(2), {"b": 1, "w": 2, "d": 4}[mm.group(3)]
        rep = (rep or "").strip()
        rep = {"repz": "repe", "repnz": "repne"}.get(rep, rep)
        b = 8 * w
        for r in ("esi", "edi", "ecx", "eax"):
            self.used.add(r)
        step = "(df ? -%d : %d)" % (w, w)
        acc = {1: "(uint8_t)eax", 2: "(uint16_t)eax", 4: "eax"}[w]
        cmpfl = "cf = a < bb; of = (((a ^ bb) & (a ^ r)) >> %d) & 1; %s" % (b - 1, self.szp("r", w))
        if op == "movs":
            body = "wr%d(edi, rd%d(esi)); esi += %s; edi += %s;" % (b, b, step, step)
        elif op == "stos":
            body = "wr%d(edi, %s); edi += %s;" % (b, acc, step)
        elif op == "lods":
            body = "{ uint32_t v = rd%d(esi); esi += %s; eax = %s; }" % (
                b, step, {1: "(eax & 0xFFFFFF00u) | v", 2: "(eax & 0xFFFF0000u) | v", 4: "v"}[w])
        elif op == "scas":
            body = "{ uint32_t a = %s, bb = rd%d(edi), r = (a - bb) & %s; edi += %s; %s }" % (acc, b, MASK[w], step, cmpfl)
        else:
            body = "{ uint32_t a = rd%d(esi), bb = rd%d(edi), r = (a - bb) & %s; esi += %s; edi += %s; %s }" % (b, b, MASK[w], step, step, cmpfl)
        if not rep:
            self.e(body)
        elif op == "movs" and rep == "rep":
            self.e("if (ecx) { rt_rep_movs(edi, esi, ecx, %d, df); { uint32_t nb = ecx * %du; if (df) { esi -= nb; edi -= nb; } else { esi += nb; edi += nb; } } ecx = 0; }" % (w, w))
        elif op == "stos" and rep == "rep":
            self.e("if (ecx) { rt_rep_stos(edi, eax, ecx, %d, df); { uint32_t nb = ecx * %du; if (df) edi -= nb; else edi += nb; } ecx = 0; }" % (w, w))
        elif rep == "rep":
            self.e("while (ecx) { %s ecx--; }" % body)
        else:
            stop = "if (!zf) break;" if rep == "repe" else "if (zf) break;"
            self.e("while (ecx) { %s ecx--; %s }" % (body, stop))
        return True

    # ------------------------------------------------------------------ misc integer
    def misc(self, i, m, ops):
        e = self.e
        lock = m.startswith("lock ")
        base = m[5:] if lock else m
        if base in ("shld", "shrd"):
            d, s_ = ops[0], ops[1]
            n = 8 * d.size
            cnt = "%du" % (ops[2].imm & 31) if ops[2].type == X.X86_OP_IMM else "(%s & 31u)" % self.reg("ecx")
            if n == 32:
                if base == "shld":
                    body = "r = (a << k) | (b >> (32 - k)); cf = (a >> (32 - k)) & 1;"
                else:
                    body = "r = (a >> k) | (b << (32 - k)); cf = (a >> (k - 1)) & 1;"
                e("{ uint32_t k = %s; if (k) { uint32_t a = %s, b = %s, r; %s of = ((r ^ a) >> 31) & 1; %s %s } }"
                  % (cnt, self.rd(d), self.rd(s_), body, self.szp("r", 4), self.wr(d, "r")))
            else:
                if base == "shld":
                    body = "uint32_t w = (a << 16) | b; r = (uint32_t)((((uint64_t)w << k) >> 16) & 0xFFFFu); cf = (w >> (32 - k)) & 1;"
                else:
                    body = "uint32_t w = (b << 16) | a; r = (w >> k) & 0xFFFFu; cf = (w >> (k - 1)) & 1;"
                e("{ uint32_t k = %s; if (k && k <= 16) { uint32_t a = %s, b = %s, r; %s of = ((r ^ a) >> 15) & 1; %s %s } }"
                  % (cnt, self.rd(d), self.rd(s_), body, self.szp("r", 2), self.wr(d, "r")))
            return True
        if base in ("bt", "bts", "btr", "btc"):
            d, b = ops
            n = 8 * d.size
            upd = {"bt": None, "bts": "v | bitm", "btr": "v & ~bitm", "btc": "v ^ bitm"}[base]
            if d.type == X.X86_OP_MEM and b.type == X.X86_OP_REG:
                # register bit offsets address memory beyond the operand
                ad = "(%s + (uint32_t)(((int32_t)%s >> 3) & ~%du))" % (self.mem_addr(d), self.rd(b), d.size - 1)
                bi = "(%s & %du)" % (self.rd(b), n - 1)
                if upd and lock:
                    fn = {"bts": "__atomic_fetch_or", "btr": "__atomic_fetch_and", "btc": "__atomic_fetch_xor"}[base]
                    arg = {"bts": "bitm", "btr": "~bitm", "btc": "bitm"}[base]
                    e("{ uint32_t ad = %s, bitm = (uint32_t)1 << %s; uint%d_t v = %s((uint%d_t *)G(ad), (uint%d_t)%s, __ATOMIC_SEQ_CST); cf = (v & bitm) != 0; }"
                      % (ad, bi, n, fn, n, n, arg))
                else:
                    e("{ uint32_t ad = %s, bitm = (uint32_t)1 << %s; uint32_t v = rd%d(ad); cf = (v & bitm) != 0; %s }"
                      % (ad, bi, n, ("wr%d(ad, (uint%d_t)(%s));" % (n, n, upd)) if upd else ""))
            else:
                bi = "(%s & %du)" % (self.rd(b, d.size) if b.type != X.X86_OP_IMM else "%du" % b.imm, n - 1)
                if upd and lock and d.type == X.X86_OP_MEM:
                    fn = {"bts": "__atomic_fetch_or", "btr": "__atomic_fetch_and", "btc": "__atomic_fetch_xor"}[base]
                    arg = {"bts": "bitm", "btr": "~bitm", "btc": "bitm"}[base]
                    e("{ uint32_t bitm = (uint32_t)1 << %s; uint%d_t v = %s((uint%d_t *)G(%s), (uint%d_t)%s, __ATOMIC_SEQ_CST); cf = (v & bitm) != 0; }"
                      % (bi, n, fn, n, self.mem_addr(d), n, arg))
                else:
                    e("{ uint32_t bitm = (uint32_t)1 << %s; uint32_t v = %s; cf = (v & bitm) != 0; %s }"
                      % (bi, self.rd(d), self.wr(d, upd) if upd else ""))
            return True
        if base in ("bsr", "bsf"):
            d, s_ = ops
            f = "%d - __builtin_clz(v)" % 31 if base == "bsr" else "__builtin_ctz(v)"
            e("{ uint32_t v = %s; zf = v == 0; if (v) { %s } }" % (self.rd(s_), self.wr(d, f)))
            return True
        if base == "bswap":
            e(self.wr(ops[0], "__builtin_bswap32(%s)" % self.rd(ops[0])))
            return True
        if base == "xchg":
            a, b = ops
            if a.type == X.X86_OP_MEM or b.type == X.X86_OP_MEM:
                mem, rg = (a, b) if a.type == X.X86_OP_MEM else (b, a)
                n = 8 * mem.size
                e("{ uint%d_t o = __atomic_exchange_n((uint%d_t *)G(%s), (uint%d_t)%s, __ATOMIC_SEQ_CST); %s }"
                  % (n, n, self.mem_addr(mem), n, self.rd(rg), self.wr(rg, "o")))
            else:
                e("{ uint32_t t = %s; %s %s }" % (self.rd(a), self.wr(a, self.rd(b)), self.wr(b, "t")))
            return True
        if base == "xadd":
            d, s_ = ops
            n = 8 * d.size
            sz = d.size
            if d.type == X.X86_OP_MEM:
                fetch = "__atomic_fetch_add((uint%d_t *)G(%s), (uint%d_t)b, __ATOMIC_SEQ_CST)" % (n, self.mem_addr(d), n) if lock \
                    else None
            else:
                fetch = None
            if fetch:
                e("{ uint32_t b = %s; uint32_t a = %s; uint32_t r = (a + b) & %s; cf = r < a; of = (((a ^ r) & (b ^ r)) >> %d) & 1; %s %s }"
                  % (self.rd(s_), fetch, MASK[sz], n - 1, self.szp("r", sz), self.wr(s_, "a")))
            else:
                e("{ uint32_t b = %s; uint32_t a = %s; uint32_t r = (a + b) & %s; cf = r < a; of = (((a ^ r) & (b ^ r)) >> %d) & 1; %s %s %s }"
                  % (self.rd(s_), self.rd(d), MASK[sz], n - 1, self.szp("r", sz), self.wr(s_, "a"), self.wr(d, "r")))
            return True
        if base == "cmpxchg":
            d, s_ = ops
            n = 8 * d.size
            sz = d.size
            acc = {1: "(uint8_t)eax", 2: "(uint16_t)eax", 4: "eax"}[sz]
            self.reg("eax")
            setacc = self.wr(self.acc_op(sz), "o")
            if d.type == X.X86_OP_MEM:
                e("{ uint%d_t o = (uint%d_t)%s; zf = __atomic_compare_exchange_n((uint%d_t *)G(%s), &o, (uint%d_t)%s, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);"
                  " { uint32_t a = %s, bb = o, r = (a - bb) & %s; cf = a < bb; of = (((a ^ bb) & (a ^ r)) >> %d) & 1; sf = (r >> %d) & 1; pf = PF(r); } if (!zf) { %s } }"
                  % (n, n, acc, n, self.mem_addr(d), n, self.rd(s_), acc, MASK[sz], n - 1, n - 1, setacc))
            else:
                e("{ uint32_t o = %s, a = %s, r = (a - o) & %s; cf = a < o; of = (((a ^ o) & (a ^ r)) >> %d) & 1; %s if (zf) { %s } else { %s } }"
                  % (self.rd(d), acc, MASK[sz], n - 1, self.szp("r", sz), self.wr(d, self.rd(s_)), setacc))
            return True
        if base == "cmpxchg8b":
            self.used.update(("eax", "edx", "ebx", "ecx"))
            e("{ uint64_t o = ((uint64_t)edx << 32) | eax; zf = __atomic_compare_exchange_n((uint64_t *)G(%s), &o, ((uint64_t)ecx << 32) | ebx, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST); if (!zf) { eax = (uint32_t)o; edx = (uint32_t)(o >> 32); } }"
              % self.mem_addr(ops[0]))
            return True
        if lock:
            d = ops[0]
            if d.type != X.X86_OP_MEM:
                raise Unsupported(m)
            n = 8 * d.size
            sz = d.size
            p = "(uint%d_t *)G(%s)" % (n, self.mem_addr(d))
            if base in ("inc", "dec"):
                fn = "__atomic_fetch_add" if base == "inc" else "__atomic_fetch_sub"
                e("{ uint32_t a = %s(%s, 1, __ATOMIC_SEQ_CST); uint32_t r = (%s) & %s; of = %s; %s }"
                  % (fn, p, "a + 1" if base == "inc" else "a - 1", MASK[sz],
                     "r == (1u << %d)" % (n - 1) if base == "inc" else "a == (1u << %d)" % (n - 1), self.szp("r", sz)))
                return True
            if base in ("add", "sub"):
                fn = "__atomic_fetch_add" if base == "add" else "__atomic_fetch_sub"
                b = self.rd(ops[1], sz)
                if base == "add":
                    fl = "r = (a + b) & %s; cf = r < a; of = (((a ^ r) & (b ^ r)) >> %d) & 1;" % (MASK[sz], n - 1)
                else:
                    fl = "r = (a - b) & %s; cf = a < b; of = (((a ^ b) & (a ^ r)) >> %d) & 1;" % (MASK[sz], n - 1)
                e("{ uint32_t b = %s; uint32_t a = %s(%s, (uint%d_t)b, __ATOMIC_SEQ_CST), r; %s %s }" % (b, fn, p, n, fl, self.szp("r", sz)))
                return True
            if base in ("or", "and", "xor"):
                fn = {"or": "__atomic_fetch_or", "and": "__atomic_fetch_and", "xor": "__atomic_fetch_xor"}[base]
                o = {"or": "|", "and": "&", "xor": "^"}[base]
                e("{ uint32_t b = %s; uint32_t a = %s(%s, (uint%d_t)b, __ATOMIC_SEQ_CST); uint32_t r = a %s b; cf = of = 0; %s }"
                  % (self.rd(ops[1], sz), fn, p, n, o, self.szp("r", sz)))
                return True
            if base in ("neg", "not", "adc", "sbb"):
                raise Unsupported(m)
            raise Unsupported(m)
        if m == "lahf":
            e("eax = (%s & 0xFFFF00FFu) | ((sf << 15) | (zf << 14) | (pf << 10) | 0x200u | (cf << 8));" % self.reg("eax"))
            return True
        if m == "sahf":
            e("{ uint32_t h = (%s >> 8) & 0xFF; sf = (h >> 7) & 1; zf = (h >> 6) & 1; pf = (h >> 2) & 1; cf = h & 1; }" % self.reg("eax"))
            return True
        if m == "pushfd":
            e(self.push("0x202u | cf | (pf << 2) | (zf << 6) | (sf << 7) | (df << 10) | (of << 11)"))
            return True
        if m == "popfd":
            self.used.add("esp")
            e("{ uint32_t f = rd32(esp); esp += 4; cf = f & 1; pf = (f >> 2) & 1; zf = (f >> 6) & 1; sf = (f >> 7) & 1; df = (f >> 10) & 1; of = (f >> 11) & 1; }")
            return True
        if m in ("clc", "stc", "cmc"):
            e({"clc": "cf = 0;", "stc": "cf = 1;", "cmc": "cf ^= 1;"}[m])
            return True
        if m == "salc":
            e("eax = (%s & 0xFFFFFF00u) | (cf ? 0xFFu : 0);" % self.reg("eax"))
            return True
        if m == "xlatb":
            e("eax = (%s & 0xFFFFFF00u) | rd8(%s + (uint8_t)eax);" % (self.reg("eax"), self.reg("ebx")))
            return True
        if m == "rdtsc":
            self.used.update(("eax", "edx"))
            e("{ uint64_t t = rt_rdtsc(); eax = (uint32_t)t; edx = (uint32_t)(t >> 32); }")
            return True
        if m == "cpuid":
            self.used.update(("eax", "ebx", "ecx", "edx"))
            e("rt_cpuid(&eax, &ebx, &ecx, &edx);")
            return True
        return False

    def acc_op(self, sz):
        class R:
            pass
        r = R()
        r.type = X.X86_OP_REG
        r.reg = {1: X.X86_REG_AL, 2: X.X86_REG_AX, 4: X.X86_REG_EAX}[sz]
        r.size = sz
        return r

    # ------------------------------------------------------------------ SSE / SSE2 / MMX
    def vsrc(self, op, size=16):
        """value of a vector source operand as an XMM-typed expression"""
        if self.is_xmm(op):
            return self.xmm(op)
        if self.is_mm(op):
            return "mmx(c->mm[%s])" % self.rn(op.reg)[2:]
        if op.type == X.X86_OP_MEM:
            if size == 16:
                return "rdx(%s)" % self.mem_addr(op)
            if size == 8:
                return "rdx64(%s)" % self.mem_addr(op)
            if size == 4:
                return "rdx32(%s)" % self.mem_addr(op)
        raise Unsupported("vector source")

    def sse(self, i, m, ops):
        e = self.e
        if not ops:
            if m in ("ldmxcsr", "stmxcsr"):
                return False
            return False
        d = ops[0]
        s = ops[1] if len(ops) > 1 else None
        X_ = self.xmm
        isx = self.is_xmm
        mmx = any(self.is_mm(o) for o in ops)
        if m == "ldmxcsr":
            e("rt_ldmxcsr(c, rd32(%s));" % self.mem_addr(d))
            return True
        if m == "stmxcsr":
            e("wr32(%s, c->mxcsr);" % self.mem_addr(d))
            return True
        # ---- moves
        if m in ("movss", "movsd") and (isx(d) or isx(s)):
            fl, w = ("f", 4) if m == "movss" else ("d", 8)
            if d.type == X.X86_OP_MEM:
                e("wr%d(%s, %s.%s[0]);" % ("f" if w == 4 else "d", self.mem_addr(d), X_(s), fl) if False else
                  "wr%s(%s, %s.%s[0]);" % ("f" if w == 4 else "d", self.mem_addr(d), X_(s), fl))
            elif s.type == X.X86_OP_MEM:
                e("{ XMM x = {0}; x.%s[0] = rd%s(%s); %s = x; }" % (fl, "f" if w == 4 else "d", self.mem_addr(s), X_(d)))
            else:
                e("%s.%s[0] = %s.%s[0];" % (X_(d), "u" if w == 4 else "q", X_(s), "u" if w == 4 else "q"))
            return True
        if m in ("movaps", "movups", "movdqa", "movdqu", "movapd", "movupd", "movntps", "movntdq", "movntpd", "lddqu"):
            if d.type == X.X86_OP_MEM:
                e("wrx(%s, %s);" % (self.mem_addr(d), X_(s)))
            else:
                e("%s = %s;" % (X_(d), self.vsrc(s)))
            return True
        if m == "movnti":
            e(self.wr(d, self.rd(s)))
            return True
        if m in ("movd", "movq"):
            if mmx:
                if self.is_mm(d):
                    k = self.rn(d.reg)[2:]
                    if s.type == X.X86_OP_MEM:
                        e("c->mm[%s] = %s;" % (k, "rd64(%s)" % self.mem_addr(s) if m == "movq" else "(uint64_t)rd32(%s)" % self.mem_addr(s)))
                    elif self.is_mm(s):
                        e("c->mm[%s] = c->mm[%s];" % (k, self.rn(s.reg)[2:]))
                    elif isx(s):
                        e("c->mm[%s] = %s.q[0];" % (k, X_(s)))
                    else:
                        e("c->mm[%s] = (uint64_t)%s;" % (k, self.rd(s, 4)))
                else:
                    k = self.rn(s.reg)[2:]
                    if d.type == X.X86_OP_MEM:
                        e("wr%d(%s, %sc->mm[%s]);" % (64 if m == "movq" else 32, self.mem_addr(d), "" if m == "movq" else "(uint32_t)", k))
                    elif isx(d):
                        e("{ XMM x = {0}; x.q[0] = c->mm[%s]; %s = x; }" % (k, X_(d)))
                    else:
                        e(self.wr(d, "(uint32_t)c->mm[%s]" % k))
                return True
            if isx(d):
                if s.type == X.X86_OP_MEM:
                    e("{ XMM x = {0}; x.q[0] = %s; %s = x; }" % ("rd64(%s)" % self.mem_addr(s) if m == "movq" else "rd32(%s)" % self.mem_addr(s), X_(d)))
                elif isx(s):
                    e("{ XMM x = {0}; x.q[0] = %s.q[0]; %s = x; }" % (X_(s), X_(d)))
                else:
                    e("{ XMM x = {0}; x.u[0] = %s; %s = x; }" % (self.rd(s, 4), X_(d)))
            else:
                if d.type == X.X86_OP_MEM:
                    e("wr%d(%s, %s.%s[0]);" % (64 if m == "movq" else 32, self.mem_addr(d), X_(s), "q" if m == "movq" else "u"))
                else:
                    e(self.wr(d, "%s.u[0]" % X_(s)))
            return True
        if m in ("movhps", "movhpd", "movlps", "movlpd"):
            k = 1 if m[3] == "h" else 0
            if d.type == X.X86_OP_MEM:
                e("wr64(%s, %s.q[%d]);" % (self.mem_addr(d), X_(s), k))
            else:
                e("%s.q[%d] = rd64(%s);" % (X_(d), k, self.mem_addr(s)))
            return True
        if m == "movlhps":
            e("%s.q[1] = %s.q[0];" % (X_(d), X_(s)))
            return True
        if m == "movhlps":
            e("%s.q[0] = %s.q[1];" % (X_(d), X_(s)))
            return True
        if m == "movq2dq":
            e("{ XMM x = {0}; x.q[0] = c->mm[%s]; %s = x; }" % (self.rn(s.reg)[2:], X_(d)))
            return True
        if m == "movdq2q":
            e("c->mm[%s] = %s.q[0];" % (self.rn(d.reg)[2:], X_(s)))
            return True
        if m in ("movmskps", "movmskpd"):
            if m == "movmskps":
                e(self.wr(d, "((%s.u[0] >> 31) | ((%s.u[1] >> 31) << 1) | ((%s.u[2] >> 31) << 2) | ((%s.u[3] >> 31) << 3))" % ((X_(s),) * 4)))
            else:
                e(self.wr(d, "((uint32_t)(%s.q[0] >> 63) | ((uint32_t)(%s.q[1] >> 63) << 1))" % (X_(s), X_(s))))
            return True
        if m == "pmovmskb":
            if self.is_mm(s):
                e(self.wr(d, "rt_pmovmskb8(c->mm[%s])" % self.rn(s.reg)[2:]))
            else:
                e(self.wr(d, "rt_pmovmskb(%s)" % X_(s)))
            return True
        # ---- scalar / packed float arithmetic
        import re
        ar = {"add": "+", "sub": "-", "mul": "*", "div": "/"}
        mm = re.match(r"^(add|sub|mul|div|min|max|sqrt|rsqrt|rcp)(ss|sd|ps|pd)$", m)
        if mm:
            op, ty = mm.groups()
            n, fl = {"ss": (1, "f"), "sd": (1, "d"), "ps": (4, "f"), "pd": (2, "d")}[ty]
            ssz = {"ss": 4, "sd": 8, "ps": 16, "pd": 16}[ty]
            src = self.vsrc(s, ssz)
            T = "float" if fl == "f" else "double"
            if op in ar:
                expr = "a %s b" % ar[op]
            elif op == "min":
                expr = "(a < b) ? a : b"
            elif op == "max":
                expr = "(a > b) ? a : b"
            elif op == "sqrt":
                expr = "sqrt%s(b)" % ("f" if fl == "f" else "")
            elif op == "rsqrt":
                expr = "1.0f / sqrtf(b)"
            else:
                expr = "1.0f / b"
            e("{ XMM s = %s; XMM *x = &%s; for (int k = 0; k < %d; k++) { %s a = x->%s[k], b = s.%s[k]; (void)a; x->%s[k] = %s; } }"
              % (src, X_(d), n, T, fl, fl, fl, expr))
            return True
        mm = re.match(r"^(h)(add|sub)(ps|pd)$", m)
        if mm:
            raise Unsupported("SSE3 " + m)
        if m in ("andps", "andnps", "orps", "xorps", "andpd", "andnpd", "orpd", "xorpd") or \
                (m in ("pand", "pandn", "por", "pxor") and not mmx):
            if m in ("xorps", "xorpd", "pxor") and isx(s) and s.reg == d.reg:
                e("memset(&%s, 0, 16);" % X_(d))
                return True
            o = "&" if "and" in m else ("^" if "xor" in m else "|")
            pre = "~" if "andn" in m else ""
            e("{ XMM s = %s; XMM *x = &%s; x->q[0] = (%sx->q[0]) %s s.q[0]; x->q[1] = (%sx->q[1]) %s s.q[1]; }"
              % (self.vsrc(s), X_(d), pre, o, pre, o))
            return True
        if m in ("pand", "pandn", "por", "pxor") and mmx:
            k = self.rn(d.reg)[2:]
            o = "&" if "and" in m else ("^" if "xor" in m else "|")
            pre = "~" if m == "pandn" else ""
            e("c->mm[%s] = (%sc->mm[%s]) %s %s;" % (k, pre, k, o, self.mmsrc(s)))
            return True
        mc = re.match(r"^cmp(eq|lt|le|unord|neq|nlt|nle|ord)(ss|sd|ps|pd)$", m)
        if mc:
            pred, ty = mc.groups()
            n, fl, ufl = {"ss": (1, "f", "u"), "sd": (1, "d", "q"), "ps": (4, "f", "u"), "pd": (2, "d", "q")}[ty]
            ssz = {"ss": 4, "sd": 8, "ps": 16, "pd": 16}[ty]
            T = "float" if fl == "f" else "double"
            cond = {"eq": "a == b", "lt": "a < b", "le": "a <= b", "unord": "a != a || b != b",
                    "neq": "!(a == b)", "nlt": "!(a < b)", "nle": "!(a <= b)", "ord": "a == a && b == b"}[pred]
            ones = "0xFFFFFFFFu" if fl == "f" else "~0ull"
            e("{ XMM s = %s; XMM *x = &%s; for (int k = 0; k < %d; k++) { %s a = x->%s[k], b = s.%s[k]; x->%s[k] = (%s) ? %s : 0; } }"
              % (self.vsrc(s, ssz), X_(d), n, T, fl, fl, ufl, cond, ones))
            return True
        if m in ("ucomiss", "comiss", "ucomisd", "comisd"):
            if m.endswith("ss"):
                a, b = "%s.f[0]" % X_(d), ("%s.f[0]" % X_(s) if isx(s) else "rdf(%s)" % self.mem_addr(s))
            else:
                a, b = "%s.d[0]" % X_(d), ("%s.d[0]" % X_(s) if isx(s) else "rdd(%s)" % self.mem_addr(s))
            e("{ double a = %s, b = %s; if (a != a || b != b) { zf = pf = cf = 1; } else { zf = a == b; pf = 0; cf = a < b; } of = sf = 0; }" % (a, b))
            return True
        # ---- conversions
        def fsrc(op):
            return "%s.f[0]" % X_(op) if isx(op) else "rdf(%s)" % self.mem_addr(op)

        def dsrc(op):
            return "%s.d[0]" % X_(op) if isx(op) else "rdd(%s)" % self.mem_addr(op)
        if m == "cvtss2sd":
            e("%s.d[0] = (double)%s;" % (X_(d), fsrc(s)))
            return True
        if m == "cvtsd2ss":
            e("%s.f[0] = (float)%s;" % (X_(d), dsrc(s)))
            return True
        if m in ("cvtsi2ss", "cvtsi2sd"):
            fl, T = ("f", "float") if m.endswith("ss") else ("d", "double")
            e("%s.%s[0] = (%s)(int32_t)%s;" % (X_(d), fl, T, self.rd(s, 4)))
            return True
        if m in ("cvttss2si", "cvttsd2si"):
            e(self.wr(d, "rt_cvtt_i32((double)%s)" % (fsrc(s) if m == "cvttss2si" else dsrc(s))))
            return True
        if m in ("cvtss2si", "cvtsd2si"):
            e(self.wr(d, "rt_cvt_i32(c, (double)%s)" % (fsrc(s) if m == "cvtss2si" else dsrc(s))))
            return True
        if m == "cvtps2pd":
            e("{ XMM s = %s, x; x.d[0] = s.f[0]; x.d[1] = s.f[1]; %s = x; }" % (self.vsrc(s, 8), X_(d)))
            return True
        if m == "cvtpd2ps":
            e("{ XMM s = %s, x = {0}; x.f[0] = (float)s.d[0]; x.f[1] = (float)s.d[1]; %s = x; }" % (self.vsrc(s), X_(d)))
            return True
        if m == "cvtdq2ps":
            e("{ XMM s = %s, x; for (int k = 0; k < 4; k++) x.f[k] = (float)s.i[k]; %s = x; }" % (self.vsrc(s), X_(d)))
            return True
        if m == "cvtdq2pd":
            e("{ XMM s = %s, x; x.d[0] = s.i[0]; x.d[1] = s.i[1]; %s = x; }" % (self.vsrc(s, 8), X_(d)))
            return True
        if m in ("cvtps2dq", "cvttps2dq"):
            fn = "rt_cvt_i32(c, " if m == "cvtps2dq" else "rt_cvtt_i32("
            e("{ XMM s = %s, x; for (int k = 0; k < 4; k++) x.u[k] = %ss.f[k]); %s = x; }" % (self.vsrc(s), fn, X_(d)))
            return True
        if m in ("cvtpd2dq", "cvttpd2dq"):
            fn = "rt_cvt_i32(c, " if m == "cvtpd2dq" else "rt_cvtt_i32("
            e("{ XMM s = %s, x = {0}; x.u[0] = %ss.d[0]); x.u[1] = %ss.d[1]); %s = x; }" % (self.vsrc(s), fn, fn, X_(d)))
            return True
        if m == "cvtpi2ps":
            e("{ XMM s = %s; %s.f[0] = (float)s.i[0]; %s.f[1] = (float)s.i[1]; }" % (self.vsrc(s, 8), X_(d), X_(d)))
            return True
        if m in ("cvtps2pi", "cvttps2pi"):
            fn = "rt_cvt_i32(c, " if m == "cvtps2pi" else "rt_cvtt_i32("
            k = self.rn(d.reg)[2:]
            e("{ XMM s = %s; c->mm[%s] = (uint64_t)%ss.f[0]) | ((uint64_t)%ss.f[1]) << 32); }" % (self.vsrc(s, 8), k, fn, fn))
            return True
        # ---- shuffles
        if m == "shufps":
            imm = ops[2].imm
            sel = [(imm >> (2 * k)) & 3 for k in range(4)]
            e("{ XMM a = %s, b = %s, x; x.u[0] = a.u[%d]; x.u[1] = a.u[%d]; x.u[2] = b.u[%d]; x.u[3] = b.u[%d]; %s = x; }"
              % (X_(d), self.vsrc(s), sel[0], sel[1], sel[2], sel[3], X_(d)))
            return True
        if m == "shufpd":
            imm = ops[2].imm
            e("{ XMM a = %s, b = %s, x; x.q[0] = a.q[%d]; x.q[1] = b.q[%d]; %s = x; }" % (X_(d), self.vsrc(s), imm & 1, (imm >> 1) & 1, X_(d)))
            return True
        if m == "pshufd":
            imm = ops[2].imm
            sel = [(imm >> (2 * k)) & 3 for k in range(4)]
            e("{ XMM a = %s, x; x.u[0] = a.u[%d]; x.u[1] = a.u[%d]; x.u[2] = a.u[%d]; x.u[3] = a.u[%d]; %s = x; }"
              % (self.vsrc(s), sel[0], sel[1], sel[2], sel[3], X_(d)))
            return True
        if m in ("pshuflw", "pshufhw"):
            imm = ops[2].imm
            sel = [(imm >> (2 * k)) & 3 for k in range(4)]
            off = 0 if m == "pshuflw" else 4
            e("{ XMM a = %s, x = a; x.w[%d] = a.w[%d]; x.w[%d] = a.w[%d]; x.w[%d] = a.w[%d]; x.w[%d] = a.w[%d]; %s = x; }"
              % ((self.vsrc(s), off, off + sel[0], off + 1, off + sel[1], off + 2, off + sel[2], off + 3, off + sel[3], X_(d))))
            return True
        if m == "pshufw":
            imm = ops[2].imm
            sel = [(imm >> (2 * k)) & 3 for k in range(4)]
            e("{ uint64_t a = %s; c->mm[%s] = %s; }" % (self.mmsrc(s), self.rn(d.reg)[2:],
              " | ".join("(((a >> %d) & 0xFFFFull) << %d)" % (16 * sel[k], 16 * k) for k in range(4))))
            return True
        if m in ("unpcklps", "unpckhps"):
            h = 2 if m == "unpckhps" else 0
            e("{ XMM a = %s, b = %s, x; x.u[0] = a.u[%d]; x.u[1] = b.u[%d]; x.u[2] = a.u[%d]; x.u[3] = b.u[%d]; %s = x; }"
              % (X_(d), self.vsrc(s), h, h, h + 1, h + 1, X_(d)))
            return True
        if m in ("unpcklpd", "unpckhpd", "punpcklqdq", "punpckhqdq"):
            h = 1 if "h" in m[4:7] or m.startswith("unpckh") or m == "punpckhqdq" else 0
            e("{ XMM a = %s, b = %s, x; x.q[0] = a.q[%d]; x.q[1] = b.q[%d]; %s = x; }" % (X_(d), self.vsrc(s), h, h, X_(d)))
            return True
        if m in ("pextrw",):
            src = "c->mm[%s] >> %d" % (self.rn(s.reg)[2:], 16 * (ops[2].imm & 3)) if self.is_mm(s) else "%s.w[%d]" % (X_(s), ops[2].imm & 7)
            e(self.wr(d, "(uint16_t)(%s)" % src))
            return True
        if m == "pinsrw":
            v = self.rd(s, 2) if s.type == X.X86_OP_MEM else "(uint16_t)%s" % self.rd(s, 4)
            if self.is_mm(d):
                k = self.rn(d.reg)[2:]
                sh = 16 * (ops[2].imm & 3)
                e("c->mm[%s] = (c->mm[%s] & ~(0xFFFFull << %d)) | ((uint64_t)(uint16_t)%s << %d);" % (k, k, sh, v, sh))
            else:
                e("%s.w[%d] = (uint16_t)%s;" % (X_(d), ops[2].imm & 7, v))
            return True
        if m in ("pslldq", "psrldq"):
            k = ops[1].imm
            e("%s = rt_%s(%s, %d);" % (X_(d), m, X_(d), k))
            return True
        # ---- packed integer
        r = self.packed_int(m, d, s, ops, mmx)
        if r:
            return True
        return False

    def mmsrc(self, op):
        if self.is_mm(op):
            return "c->mm[%s]" % self.rn(op.reg)[2:]
        if op.type == X.X86_OP_MEM:
            return "rd64(%s)" % self.mem_addr(op)
        raise Unsupported("mmx source")

    def packed_int(self, m, d, s, ops, mmx):
        """Integer SIMD on XMM (16 bytes) or MMX (8 bytes) registers, through the V8/V16 helpers."""
        import re
        lanes = {"b": (1, "b", "sb"), "w": (2, "w", "sw"), "d": (4, "u", "i"), "q": (8, "q", "sq")}
        nbytes = 8 if mmx else 16

        def load(op):
            if mmx:
                return "mmx(%s)" % self.mmsrc(op) if not self.is_mm(op) or True else ""
            return self.vsrc(op)

        def dst():
            return "c->mm[%s]" % self.rn(d.reg)[2:] if mmx else self.xmm(d)

        def begin():
            if mmx:
                return "XMM x = mmx(%s), s = %s;" % (dst(), "mmx(%s)" % self.mmsrc(s) if s.type != X.X86_OP_IMM else "x")
            return "XMM x = %s, s = %s;" % (dst(), self.vsrc(s) if s.type != X.X86_OP_IMM else "x")

        def end():
            return ("%s = x.q[0];" % dst()) if mmx else ("%s = x;" % dst())

        mm = re.match(r"^p(add|sub)(us|s)?([bwdq])$", m)
        if mm:
            op, sat, ln = mm.groups()
            w, uf, sf = lanes[ln]
            n = nbytes // w
            o = "+" if op == "add" else "-"
            if not sat:
                body = "for (int k = 0; k < %d; k++) x.%s[k] = x.%s[k] %s s.%s[k];" % (n, uf, uf, o, uf)
            else:
                f, T = (sf, "int32_t") if sat == "s" else (uf, "int32_t")
                lo, hi = {("s", "b"): (-128, 127), ("s", "w"): (-32768, 32767), ("us", "b"): (0, 255), ("us", "w"): (0, 65535)}[(sat, ln)]
                body = "for (int k = 0; k < %d; k++) { %s v = (%s)x.%s[k] %s (%s)s.%s[k]; x.%s[k] = v < %d ? %d : v > %d ? %d : v; }" % (
                    n, T, T, f, o, T, f, f, lo, lo, hi, hi)
            self.e("{ %s %s %s }" % (begin(), body, end()))
            return True
        mm = re.match(r"^pcmp(eq|gt)([bwd])$", m)
        if mm:
            op, ln = mm.groups()
            w, uf, sf = lanes[ln]
            n = nbytes // w
            f = uf if op == "eq" else sf
            o = "==" if op == "eq" else ">"
            self.e("{ %s for (int k = 0; k < %d; k++) x.%s[k] = (x.%s[k] %s s.%s[k]) ? (%s)-1 : 0; %s }" % (
                begin(), n, uf, f, o, f, {1: "uint8_t", 2: "uint16_t", 4: "uint32_t"}[w], end()))
            return True
        mm = re.match(r"^ps(ll|rl|ra)([wdq])$", m)
        if mm:
            op, ln = mm.groups()
            w, uf, sf = lanes[ln]
            n = nbytes // w
            bits = 8 * w
            if s.type == X.X86_OP_IMM:
                cnt = "%du" % s.imm
            else:
                cnt = "(uint32_t)(s.q[0] > 255 ? 255 : s.q[0])"
            if op == "ll":
                body = "for (int k = 0; k < %d; k++) x.%s[k] = cnt >= %d ? 0 : x.%s[k] << cnt;" % (n, uf, bits, uf)
            elif op == "rl":
                body = "for (int k = 0; k < %d; k++) x.%s[k] = cnt >= %d ? 0 : x.%s[k] >> cnt;" % (n, uf, bits, uf)
            else:
                body = "for (int k = 0; k < %d; k++) x.%s[k] = x.%s[k] >> (cnt >= %d ? %d : cnt);" % (n, sf, sf, bits, bits - 1)
            self.e("{ %s uint32_t cnt = %s; %s %s }" % (begin(), cnt, body, end()))
            return True
        mm = re.match(r"^punpck(l|h)(bw|wd|dq)$", m)
        if mm:
            h, kind = mm.groups()
            w = {"bw": 1, "wd": 2, "dq": 4}[kind]
            f = {1: "b", 2: "w", 4: "u"}[w]
            n = nbytes // w
            half = n // 2
            off = half if h == "h" else 0
            self.e("{ %s XMM y; for (int k = 0; k < %d; k++) { y.%s[2*k] = x.%s[%d+k]; y.%s[2*k+1] = s.%s[%d+k]; } x = y; %s }" % (
                begin(), half, f, f, off, f, f, off, end()))
            return True
        if m in ("packsswb", "packssdw", "packuswb"):
            if m == "packsswb":
                src, dstf, lo, hi, n = "sw", "sb", -128, 127, nbytes // 2
            elif m == "packssdw":
                src, dstf, lo, hi, n = "i", "sw", -32768, 32767, nbytes // 4
            else:
                src, dstf, lo, hi, n = "sw", "b", 0, 255, nbytes // 2
            self.e("{ %s XMM y; for (int k = 0; k < %d; k++) { int32_t a = x.%s[k], b = s.%s[k]; y.%s[k] = a < %d ? %d : a > %d ? %d : a; y.%s[%d+k] = b < %d ? %d : b > %d ? %d : b; } x = y; %s }" % (
                begin(), n, src, src, dstf, lo, lo, hi, hi, dstf, n, lo, lo, hi, hi, end()))
            return True
        if m in ("pmullw", "pmulhw", "pmulhuw"):
            n = nbytes // 2
            if m == "pmullw":
                body = "x.w[k] = (uint16_t)((int32_t)x.sw[k] * s.sw[k]);"
            elif m == "pmulhw":
                body = "x.w[k] = (uint16_t)(((int32_t)x.sw[k] * s.sw[k]) >> 16);"
            else:
                body = "x.w[k] = (uint16_t)(((uint32_t)x.w[k] * s.w[k]) >> 16);"
            self.e("{ %s for (int k = 0; k < %d; k++) %s %s }" % (begin(), n, body, end()))
            return True
        if m == "pmuludq":
            n = nbytes // 8
            self.e("{ %s for (int k = 0; k < %d; k++) x.q[k] = (uint64_t)x.u[2*k] * s.u[2*k]; %s }" % (begin(), n, end()))
            return True
        if m == "pmaddwd":
            n = nbytes // 4
            self.e("{ %s for (int k = 0; k < %d; k++) x.i[k] = (int32_t)x.sw[2*k] * s.sw[2*k] + (int32_t)x.sw[2*k+1] * s.sw[2*k+1]; %s }" % (begin(), n, end()))
            return True
        if m in ("pmaxsw", "pminsw", "pmaxub", "pminub"):
            f, n = ("sw", nbytes // 2) if m.endswith("sw") else ("b", nbytes)
            o = ">" if "max" in m else "<"
            self.e("{ %s for (int k = 0; k < %d; k++) x.%s[k] = (x.%s[k] %s s.%s[k]) ? x.%s[k] : s.%s[k]; %s }" % (begin(), n, f, f, o, f, f, f, end()))
            return True
        if m in ("pavgb", "pavgw"):
            f, n = ("b", nbytes) if m == "pavgb" else ("w", nbytes // 2)
            self.e("{ %s for (int k = 0; k < %d; k++) x.%s[k] = (x.%s[k] + s.%s[k] + 1) >> 1; %s }" % (begin(), n, f, f, f, end()))
            return True
        if m == "psadbw":
            groups = nbytes // 8
            self.e("{ %s for (int g = 0; g < %d; g++) { uint32_t t = 0; for (int k = 0; k < 8; k++) { int v = (int)x.b[8*g+k] - s.b[8*g+k]; t += v < 0 ? -v : v; } x.q[g] = t; } %s }" % (begin(), groups, end()))
            return True
        return False

    # ------------------------------------------------------------------ x87
    def x87(self, i):
        b = self.opcode_bytes(i)
        if not b or not (0xD8 <= b[0] <= 0xDF):
            if i.mnemonic in ("wait", "fwait"):
                return True
            return False
        op, modrm = b[0], b[1]
        mod, reg, rm = modrm >> 6, (modrm >> 3) & 7, modrm & 7
        e = self.e
        ST = lambda k: "ST(%d)" % k
        if mod != 3:
            mops = [o for o in i.operands if o.type == X.X86_OP_MEM]
            if not mops:
                raise Unsupported("x87 memory operand")
            a = self.mem_addr(mops[0])
            arith = {0: "x + y", 1: "x * y", 4: "x - y", 5: "y - x", 6: "x / y", 7: "y / x"}
            if op in (0xD8, 0xDC, 0xDA, 0xDE):
                if op == 0xD8:
                    y = "(double)rdf(%s)" % a
                elif op == 0xDC:
                    y = "rdd(%s)" % a
                elif op == 0xDA:
                    y = "(double)(int32_t)rd32(%s)" % a
                else:
                    y = "(double)(int16_t)rd16(%s)" % a
                if reg in arith:
                    e("{ double x = ST(0), y = %s; ST(0) = %s; }" % (y, arith[reg]))
                else:
                    e("fcom(c, ST(0), %s);%s" % (y, " FPOP();" if reg == 3 else ""))
                return True
            if op == 0xD9:
                if reg == 0:
                    e("FPUSH((double)rdf(%s));" % a)
                elif reg in (2, 3):
                    e("wrf(%s, (float)ST(0));%s" % (a, " FPOP();" if reg == 3 else ""))
                elif reg == 4:
                    e("rt_fldenv(c, %s);" % a)
                elif reg == 5:
                    e("rt_fldcw(c, rd16(%s));" % a)
                elif reg == 6:
                    e("rt_fnstenv(c, %s);" % a)
                elif reg == 7:
                    e("wr16(%s, c->fcw);" % a)
                else:
                    raise Unsupported("x87 D9 /%d" % reg)
                return True
            if op == 0xDB:
                if reg == 0:
                    e("FPUSH((double)(int32_t)rd32(%s));" % a)
                elif reg == 1:
                    e("wr32(%s, (uint32_t)fist32(c, ST(0), 1)); FPOP();" % a)
                elif reg in (2, 3):
                    e("wr32(%s, (uint32_t)fist32(c, ST(0), 0));%s" % (a, " FPOP();" if reg == 3 else ""))
                elif reg == 5:
                    e("FPUSH(rd80(%s));" % a)
                elif reg == 7:
                    e("wr80(%s, ST(0)); FPOP();" % a)
                else:
                    raise Unsupported("x87 DB /%d" % reg)
                return True
            if op == 0xDD:
                if reg == 0:
                    e("FPUSH(rdd(%s));" % a)
                elif reg == 1:
                    e("wr64(%s, (uint64_t)fist64(c, ST(0), 1)); FPOP();" % a)
                elif reg in (2, 3):
                    e("wrd(%s, ST(0));%s" % (a, " FPOP();" if reg == 3 else ""))
                elif reg == 4:
                    e("rt_frstor(c, %s);" % a)
                elif reg == 6:
                    e("rt_fnsave(c, %s);" % a)
                elif reg == 7:
                    e("wr16(%s, FSW());" % a)
                else:
                    raise Unsupported("x87 DD /%d" % reg)
                return True
            if op == 0xDF:
                if reg == 0:
                    e("FPUSH((double)(int16_t)rd16(%s));" % a)
                elif reg == 1:
                    e("wr16(%s, (uint16_t)fist16(c, ST(0), 1)); FPOP();" % a)
                elif reg in (2, 3):
                    e("wr16(%s, (uint16_t)fist16(c, ST(0), 0));%s" % (a, " FPOP();" if reg == 3 else ""))
                elif reg == 4:
                    e("FPUSH(rt_fbld(%s));" % a)
                elif reg == 5:
                    e("FPUSH((double)(int64_t)rd64(%s));" % a)
                elif reg == 6:
                    e("rt_fbstp(c, %s, ST(0)); FPOP();" % a)
                elif reg == 7:
                    e("wr64(%s, (uint64_t)fist64(c, ST(0), 0)); FPOP();" % a)
                return True
            raise Unsupported("x87 %02x" % op)
        # register forms
        k = rm
        if op == 0xD8:
            ex = {0: "x + y", 1: "x * y", 4: "x - y", 5: "y - x", 6: "x / y", 7: "y / x"}
            if reg in ex:
                e("{ double x = ST(0), y = ST(%d); ST(0) = %s; }" % (k, ex[reg]))
            else:
                e("fcom(c, ST(0), ST(%d));%s" % (k, " FPOP();" if reg == 3 else ""))
            return True
        if op in (0xDC, 0xDE):
            # st(i) = st(i) op st(0); DC/DE E0 is fsubr (st0 - sti), E8 fsub (sti - st0), F0 fdivr, F8 fdiv
            ex = {0: "x + y", 1: "x * y", 4: "y - x", 5: "x - y", 6: "y / x", 7: "x / y"}
            pop = " FPOP();" if op == 0xDE else ""
            if reg in ex:
                e("{ double x = ST(%d), y = ST(0); ST(%d) = %s;%s }" % (k, k, ex[reg], pop))
                return True
            if op == 0xDE and reg == 3 and k == 1:
                e("fcom(c, ST(0), ST(1)); FPOP(); FPOP();")
                return True
            if op == 0xDC and reg in (2, 3):
                e("fcom(c, ST(0), ST(%d));%s" % (k, " FPOP();" if reg == 3 else ""))
                return True
            raise Unsupported("x87 %02x %02x" % (op, modrm))
        if op == 0xD9:
            if reg == 0:
                e("{ double v = ST(%d); FPUSH(v); }" % k)
                return True
            if reg == 1:
                e("{ double t = ST(0); ST(0) = ST(%d); ST(%d) = t; }" % (k, k))
                return True
            sub = modrm
            table = {
                0xD0: "",
                0xE0: "ST(0) = -ST(0);",
                0xE1: "ST(0) = fabs(ST(0));",
                0xE4: "fcom(c, ST(0), 0.0);",
                0xE5: "rt_fxam(c);",
                0xE8: "FPUSH(1.0);",
                0xE9: "FPUSH(3.321928094887362347870319429489390175864831393);",
                0xEA: "FPUSH(1.442695040888963407359924681001892137426645954);",
                0xEB: "FPUSH(3.141592653589793238462643383279502884197169399);",
                0xEC: "FPUSH(0.301029995663981195213738894724493026768189881);",
                0xED: "FPUSH(0.693147180559945309417232121458176568075500134);",
                0xEE: "FPUSH(0.0);",
                0xF0: "ST(0) = exp2(ST(0)) - 1.0;",
                0xF1: "{ double v = ST(1) * log2(ST(0)); FPOP(); ST(0) = v; }",
                0xF2: "ST(0) = tan(ST(0)); FPUSH(1.0); c->fsw &= ~0x400u;",
                0xF3: "{ double v = atan2(ST(1), ST(0)); FPOP(); ST(0) = v; }",
                0xF4: "{ int ex; double m = frexp(ST(0), &ex); ST(0) = (double)(ex - 1); FPUSH(m * 2.0); }",
                0xF5: "rt_fprem(c, 1);",
                0xF6: "c->ftop = (c->ftop - 1) & 7;",
                0xF7: "c->ftop = (c->ftop + 1) & 7;",
                0xF8: "rt_fprem(c, 0);",
                0xF9: "{ double v = ST(1) * log2(ST(0) + 1.0); FPOP(); ST(0) = v; }",
                0xFA: "ST(0) = sqrt(ST(0));",
                0xFB: "{ double v = ST(0); ST(0) = sin(v); FPUSH(cos(v)); c->fsw &= ~0x400u; }",
                0xFC: "ST(0) = rt_frndint(c, ST(0));",
                0xFD: "ST(0) = ldexp(ST(0), (int)trunc(ST(1)));",
                0xFE: "ST(0) = sin(ST(0)); c->fsw &= ~0x400u;",
                0xFF: "ST(0) = cos(ST(0)); c->fsw &= ~0x400u;",
            }
            if sub in table:
                if table[sub]:
                    e(table[sub])
                return True
            raise Unsupported("x87 D9 %02x" % modrm)
        if op == 0xDA:
            if modrm == 0xE9:
                e("fucom(c, ST(0), ST(1)); FPOP(); FPOP();")
                return True
            conds = {0: "cf", 1: "zf", 2: "(cf || zf)", 3: "pf"}
            if reg in conds:
                e("if (%s) ST(0) = ST(%d);" % (conds[reg], k))
                return True
            raise Unsupported("x87 DA %02x" % modrm)
        if op == 0xDB:
            conds = {0: "!cf", 1: "!zf", 2: "(!cf && !zf)", 3: "!pf"}
            if reg in conds:
                e("if (%s) ST(0) = ST(%d);" % (conds[reg], k))
                return True
            if modrm == 0xE2:
                e("c->fsw &= 0x7F00u;")
                return True
            if modrm == 0xE3:
                e("rt_fninit(c);")
                return True
            if reg == 5:
                e("fcomi(ST(0), ST(%d), &zf, &pf, &cf); of = sf = 0;" % k)
                return True
            if reg == 6:
                e("fcomi(ST(0), ST(%d), &zf, &pf, &cf); of = sf = 0;" % k)
                return True
            if modrm in (0xE0, 0xE1, 0xE4):
                return True  # feni/fdisi/fsetpm: no effect on later processors
            raise Unsupported("x87 DB %02x" % modrm)
        if op == 0xDD:
            if reg == 0:
                return True  # ffree: tags are not tracked
            if reg in (2, 3):
                e("ST(%d) = ST(0);%s" % (k, " FPOP();" if reg == 3 else ""))
                return True
            if reg in (4, 5):
                e("fucom(c, ST(0), ST(%d));%s" % (k, " FPOP();" if reg == 5 else ""))
                return True
            raise Unsupported("x87 DD %02x" % modrm)
        if op == 0xDE:
            raise Unsupported("x87 DE %02x" % modrm)
        if op == 0xDF:
            if modrm == 0xE0:
                e("eax = (%s & 0xFFFF0000u) | FSW();" % self.reg("eax"))
                return True
            if reg in (5, 6):
                e("fcomi(ST(0), ST(%d), &zf, &pf, &cf); of = sf = 0; FPOP();" % k)
                return True
            if reg == 0:
                e("FPOP();")  # ffreep
                return True
            raise Unsupported("x87 DF %02x" % modrm)
        return False
