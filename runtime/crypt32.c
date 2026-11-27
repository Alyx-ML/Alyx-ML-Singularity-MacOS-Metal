/* crypt32.dll: CryptProtectData / CryptUnprotectData (DPAPI) for the current Mac user.
 * Windows binds the protection to the user's logon secret. Here the secret is a random 32-byte key in
 * <data root>/dpapi.key (mode 0600), made on first use. Protected blob:
 *   "SMDP" | u32 version 1 | u32 description bytes | description (UTF-16) | iv[16] | AES-256-CBC ciphertext | HMAC-SHA256[32]
 * The encryption and MAC keys are HMAC-SHA256(secret, "enc" | entropy) and HMAC-SHA256(secret, "mac" | entropy),
 * so data protected with optional entropy needs the same entropy to decrypt, as on Windows.
 * DATA_BLOB (32-bit): cbData +0, pbData +4. Output buffers come from LocalAlloc (the process heap). */
#include "handles.h"
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonHMAC.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MAXBLOB (64u << 20)
static pthread_mutex_t kmu = PTHREAD_MUTEX_INITIALIZER;
static uint8_t secret[32];
static int have_secret;

static bool load_secret(void) {   /* kmu held */
    if (have_secret) return true;
    char path[1200];
    snprintf(path, sizeof path, "%s/dpapi.key", rt_data_root());
    int fd = open(path, O_RDONLY);
    if (fd >= 0) {
        ssize_t n = read(fd, secret, sizeof secret);
        close(fd);
        if (n != (ssize_t)sizeof secret) { rt_log("[crypt32] %s is damaged", path); return false; }
        have_secret = 1;
        return true;
    }
    if (errno != ENOENT) { rt_log("[crypt32] cannot read %s: %s", path, strerror(errno)); return false; }
    arc4random_buf(secret, sizeof secret);
    fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) { rt_log("[crypt32] cannot create %s: %s", path, strerror(errno)); return false; }
    ssize_t n = write(fd, secret, sizeof secret);
    if (close(fd) != 0 || n != (ssize_t)sizeof secret) { unlink(path); rt_log("[crypt32] cannot write %s", path); return false; }
    have_secret = 1;
    return true;
}
static bool keys(uint32_t entropy, uint8_t enc[32], uint8_t mac[32]) {
    uint32_t en = 0, ep = 0;
    if (entropy) { en = rd32(entropy); ep = rd32(entropy + 4); if (en > MAXBLOB || (en && !rt_vm_committed(ep, en))) return false; }
    pthread_mutex_lock(&kmu);
    bool ok = load_secret();
    if (ok) {
        CCHmacContext h;
        CCHmacInit(&h, kCCHmacAlgSHA256, secret, sizeof secret); CCHmacUpdate(&h, "enc", 3); if (en) CCHmacUpdate(&h, G(ep), en); CCHmacFinal(&h, enc);
        CCHmacInit(&h, kCCHmacAlgSHA256, secret, sizeof secret); CCHmacUpdate(&h, "mac", 3); if (en) CCHmacUpdate(&h, G(ep), en); CCHmacFinal(&h, mac);
    }
    pthread_mutex_unlock(&kmu);
    return ok;
}
static bool blob_in(uint32_t b, uint32_t *n, uint32_t *p) {
    if (!b) return false;
    *n = rd32(b); *p = rd32(b + 4);
    return *n <= MAXBLOB && (!*n || rt_vm_committed(*p, *n));
}

/* CryptProtectData(pDataIn, szDataDescr, pOptionalEntropy, pvReserved, pPromptStruct, dwFlags, pDataOut) */
STDCALL(crypt32, CryptProtectData, 7) {
    uint32_t in = ARG(0), descr = ARG(1), entropy = ARG(2), out = ARG(6);
    uint32_t n, p;
    if (!blob_in(in, &n, &p) || !out) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint32_t dl = descr ? 2u * (uint32_t)gwcslen(descr) : 0;
    if (dl > 0x10000) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    uint8_t ek[32], mk[32];
    if (!keys(entropy, ek, mk)) { rt_set_last_error(0x8009000Bu); return 0; }   /* NTE_BAD_KEY_STATE */
    size_t clen = (n / 16 + 1) * 16;
    uint32_t total = 12 + dl + 16 + (uint32_t)clen + 32;
    uint8_t *buf = malloc(total);
    if (!buf) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    memcpy(buf, "SMDP", 4);
    uint32_t v = 1; memcpy(buf + 4, &v, 4); memcpy(buf + 8, &dl, 4);
    if (dl) memcpy(buf + 12, G(descr), dl);
    uint8_t *iv = buf + 12 + dl;
    arc4random_buf(iv, 16);
    size_t moved = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, ek, 32, iv, n ? G(p) : (const void *)"", n,
                                 iv + 16, clen, &moved);
    if (st != kCCSuccess || moved != clen) { free(buf); rt_set_last_error(0x80090020u); return 0; }   /* NTE_FAIL */
    CCHmac(kCCHmacAlgSHA256, mk, 32, buf, total - 32, buf + total - 32);
    uint32_t g = gmalloc(total);
    if (!g) { free(buf); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    memcpy(G(g), buf, total);
    free(buf);
    wr32(out, total); wr32(out + 4, g);
    return 1;
}
/* CryptUnprotectData(pDataIn, ppszDataDescr, pOptionalEntropy, pvReserved, pPromptStruct, dwFlags, pDataOut) */
STDCALL(crypt32, CryptUnprotectData, 7) {
    uint32_t in = ARG(0), pdescr = ARG(1), entropy = ARG(2), out = ARG(6);
    uint32_t n, p;
    if (!blob_in(in, &n, &p) || !out) { rt_set_last_error(ERROR_INVALID_PARAMETER); return 0; }
    const uint8_t *b = G(p);
    uint32_t dl;
    if (n < 12 + 16 + 16 + 32 || memcmp(b, "SMDP", 4) || rd32(p + 4) != 1 || (dl = rd32(p + 8)) > n - 76 || (n - 12 - dl - 16 - 32) % 16) {
        rt_set_last_error(0x8009000Du);   /* NTE_BAD_DATA */
        return 0;
    }
    uint8_t ek[32], mk[32], tag[32];
    if (!keys(entropy, ek, mk)) { rt_set_last_error(0x8009000Bu); return 0; }
    CCHmac(kCCHmacAlgSHA256, mk, 32, b, n - 32, tag);
    uint8_t diff = 0;
    for (int i = 0; i < 32; i++) diff |= (uint8_t)(tag[i] ^ b[n - 32 + i]);
    if (diff) { rt_set_last_error(0x8009000Du); return 0; }
    const uint8_t *iv = b + 12 + dl;
    size_t clen = n - 12 - dl - 16 - 32, moved = 0;
    uint8_t *plain = malloc(clen);
    if (!plain) { rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding, ek, 32, iv, iv + 16, clen, plain, clen, &moved) != kCCSuccess) {
        free(plain); rt_set_last_error(0x8009000Du); return 0;
    }
    uint32_t g = gmalloc(moved ? (uint32_t)moved : 1);
    uint32_t gd = 0;
    if (pdescr) gd = gmalloc(dl + 2);
    if (!g || (pdescr && !gd)) { gfree(g); gfree(gd); free(plain); rt_set_last_error(ERROR_NOT_ENOUGH_MEMORY); return 0; }
    if (moved) memcpy(G(g), plain, moved);
    free(plain);
    if (pdescr) { if (dl) memcpy(G(gd), b + 12, dl); wr16(gd + dl, 0); wr32(pdescr, gd); }
    wr32(out, (uint32_t)moved); wr32(out + 4, g);
    return 1;
}
