"""Test cases of the x86 translator (tools/xlat.py) for the runtime tests (tests/rt_tests.c).

Usage: python3 tests/xlat_cases.py OUTPUT.c

The script translates the small x86 functions of FUNCS to C with tools/xlat.py, the translator of the port. It
writes the C functions and the table xlat_cases (tests/xlat_cases.h) to OUTPUT.c. The table has one entry for each
call of CALLS: the guest address of the function, its arguments and the value that EAX must have after the call.
The expected values come from the x86 instruction rules, not from the translator. tests/rt_tests.c runs each call
through rt_invoke and compares EAX.

The script needs the Python package capstone, as the translator does.
"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tools"))
import xlat  # noqa: E402

BASE = 0x00401000
SLOT = 0x40  # each function starts at a multiple of SLOT bytes from BASE

# name -> machine code. The comment gives the instructions. A function reads its arguments from the stack.
FUNCS = [
    # mov eax,[esp+4]; add eax,[esp+8]; ret
    ("add2", "8B 44 24 04 03 44 24 08 C3"),
    # xor eax,eax; mov ecx,[esp+4]; L: add eax,ecx; dec ecx; jnz L; ret
    ("triangle", "33 C0 8B 4C 24 04 03 C1 49 75 FB C3"),
    # mov eax,[esp+4]; sub eax,[esp+8]; sbb edx,edx; mov eax,edx; ret
    ("borrow", "8B 44 24 04 2B 44 24 08 1B D2 8B C2 C3"),
    # movzx eax,byte [esp+4]; shl eax,4; sar eax,1; imul eax,eax,3; ret
    ("shift_mul", "0F B6 44 24 04 C1 E0 04 D1 F8 6B C0 03 C3"),
    # push [esp+8]; push [esp+8]; call add2; add esp,8; ret
    ("call_add2", "FF 74 24 08 FF 74 24 08 E8 {add2} 83 C4 08 C3"),
    # mov eax,[esp+4]; cmp eax,[esp+8]; setl al; movzx eax,al; ret
    ("less_signed", "8B 44 24 04 3B 44 24 08 0F 9C C0 0F B6 C0 C3"),
    # mov eax,[esp+4]; xor edx,edx; div dword [esp+8]; mov eax,edx; ret
    ("remainder", "8B 44 24 04 33 D2 F7 74 24 08 8B C2 C3"),
    # push ebp; mov ebp,esp; push ecx; mov eax,[ebp+8]; mov [ebp-4],eax; mov eax,[ebp-4]; neg eax; mov esp,ebp;
    # pop ebp; ret 4
    ("negate_stdcall", "55 8B EC 51 8B 45 08 89 45 FC 8B 45 FC F7 D8 8B E5 5D C2 04 00"),
]

# (function, arguments, expected EAX)
CALLS = [
    ("add2", [7, 35], 42),
    ("add2", [0xFFFFFFFF, 2], 1),
    ("triangle", [10], 55),
    ("triangle", [1], 1),
    ("borrow", [1, 2], 0xFFFFFFFF),
    ("borrow", [2, 1], 0),
    ("shift_mul", [0x1FF], 0x17E8),
    ("call_add2", [100, 23], 123),
    ("less_signed", [0xFFFFFFFB, 3], 1),
    ("less_signed", [3, 0xFFFFFFFB], 0),
    ("remainder", [100, 7], 2),
    ("negate_stdcall", [5], 0xFFFFFFFB),
]


class Image:
    """The part of the PE32 class (tools/pe32.py) that the translator reads."""

    def __init__(self, base, mem):
        self.base, self.mem, self.span = base, mem, len(mem)
        self.imports = {}

    def is_code(self, a):
        return self.base <= a < self.base + self.span

    def read(self, a, n):
        o = a - self.base
        if o < 0 or o + n > self.span:
            raise ValueError("read outside image: 0x%x" % a)
        return bytes(self.mem[o:o + n])


def assemble():
    """The image bytes and the address of each function. "{name}" is the rel32 operand of a call to that function."""
    addr = {name: BASE + k * SLOT for k, (name, _) in enumerate(FUNCS)}
    mem = bytearray(b"\xCC" * (SLOT * len(FUNCS)))
    for name, text in FUNCS:
        code = bytearray()
        for tok in text.split():
            if tok.startswith("{"):
                target = addr[tok[1:-1]]
                code += struct.pack("<i", target - (addr[name] + len(code) + 4))
            else:
                code.append(int(tok, 16))
        if len(code) > SLOT:
            raise SystemExit("%s: the function is longer than %d bytes" % (name, SLOT))
        o = addr[name] - BASE
        mem[o:o + len(code)] = code
    return mem, addr


def main():
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    mem, addr = assemble()
    mod = xlat.Module(Image(BASE, mem), addr.values(), {}, {}, set())
    bodies = []
    for name, _ in FUNCS:
        g = xlat.FuncGen(mod, addr[name])
        bodies.append("/* %s */\n%s" % (name, g.gen()))
        if g.unsupported:
            raise SystemExit("%s: the translator does not support %s" % (name, ", ".join(sorted(g.unsupported))))
        if g.imports or g.refs - set(addr.values()):
            raise SystemExit("%s: the function refers to code outside the test image" % name)
    out = ['#include "cpu.h"', '#include "xlat_cases.h"']
    out += ["void F_%08x(CPU *restrict c);" % a for a in sorted(addr.values())]
    out += [""] + bodies + [""]
    out.append("const XlatCase xlat_cases[] = {")
    for name, args, want in CALLS:
        if len(args) > 4:
            raise SystemExit("%s: a test call has at most 4 arguments" % name)
        out.append('    {"%s", 0x%08xu, F_%08x, %d, {%s}, 0x%08xu},' % (
            name, addr[name], addr[name], len(args), ", ".join("0x%08xu" % a for a in args), want))
    out.append("};")
    out.append("const int xlat_ncases = %d;" % len(CALLS))
    with open(sys.argv[1], "w") as f:
        f.write("\n".join(out) + "\n")


if __name__ == "__main__":
    main()
