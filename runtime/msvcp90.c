/* msvcp90.dll: the std::basic_string<char> members that the game imports (thiscall: this in ECX, the
 * callee removes its stack arguments).
 * Visual C++ 2008 layout (28 bytes), confirmed by the game's inline exception::what():
 *   +0  allocator (empty)
 *   +4  _Bx: 16-byte buffer when _Myres < 16, else a pointer to the heap copy
 *   +20 _Mysize
 *   +24 _Myres  (15 for the buffer) */
#include "rt.h"
#include <string.h>

#define BUF 16u

static uint32_t str_init(uint32_t self, uint32_t src, uint32_t n) {
    if (n >= 0x7FFFFFF0u) rt_fatal("std::string of %u bytes", n);   /* basic_string::max_size: the library throws length_error */
    if (n < BUF) {
        if (n) memmove(G(self + 4), G(src), n);
        wr8(self + 4 + n, 0);
        wr32(self + 24, BUF - 1);
    } else {
        uint32_t res = n | (BUF - 1);
        uint32_t p = gmalloc(res + 1);
        if (!p) rt_fatal("out of guest memory for a std::string of %u bytes", n);   /* operator new throws bad_alloc */
        memcpy(G(p), G(src), n);
        wr8(p + n, 0);
        wr32(self + 4, p);
        wr32(self + 24, res);
    }
    wr32(self + 20, n);
    return self;
}
static uint32_t str_data(uint32_t self) { return rd32(self + 24) < BUF ? self + 4 : rd32(self + 4); }

/* basic_string(const char *) */
RAW_AS(msvcp90, __0__basic_string_DU__char_traits_D_std__V__allocator_D_2__std__QAE_PBD_Z,
       "??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@PBD@Z") {
    uint32_t self = c->ecx, s = ARG(0);
    if (!s) rt_fatal("std::string constructed from a NULL pointer (return address 0x%08x)", rd32(c->esp));   /* invalid_argument */
    c->eax = str_init(self, s, (uint32_t)gstrlen(s));
    c->esp += 8;
}
/* basic_string(const basic_string &) */
RAW_AS(msvcp90, __0__basic_string_DU__char_traits_D_std__V__allocator_D_2__std__QAE_ABV01__Z,
       "??0?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@ABV01@@Z") {
    uint32_t self = c->ecx, o = ARG(0);
    c->eax = str_init(self, str_data(o), rd32(o + 20));
    c->esp += 8;
}
/* ~basic_string() */
RAW_AS(msvcp90, __1__basic_string_DU__char_traits_D_std__V__allocator_D_2__std__QAE_XZ,
       "??1?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QAE@XZ") {
    uint32_t self = c->ecx;
    if (rd32(self + 24) >= BUF) gfree(rd32(self + 4));
    wr32(self + 24, BUF - 1); wr32(self + 20, 0); wr8(self + 4, 0);
    c->esp += 4;
}
