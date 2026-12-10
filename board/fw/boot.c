// Secure boot ROM, the only program in the bitstream (boot.hex). The hardware ignores writes to its 24 KB
// (board_core.v), so neither an application nor the DMA can change it or the public key in it.
//
// It takes an application image over the UART and starts it only if the image carries two valid signatures,
// ML-DSA-87 (lattice, FIPS 204) and SLH-DSA-SHAKE-256s (hash-based, FIPS 205), made with the keys whose public
// halves are in this ROM (boot_key.h), and if its version is not below MIN_VERSION. A hybrid: a forger has to
// break both schemes, and SLH-DSA rests only on the security of SHAKE256.
// Image (made by host/sign_image.py, host side of the protocol: host/boot_image.ps1):
//   header, 4 x u32 little-endian: magic "DSB2", version, load address (0x6000), length
//   the application, length bytes
//   ML-DSA-87 signature (4627 bytes) and SLH-DSA-SHAKE-256s signature (29 792 bytes) of header || application,
//   pure ML-DSA / SLH-DSA with the context string CTX
// The signatures cover the header too, so the version and the load address cannot be changed either.
// The image is received into its final place and verified there (no copy after the check). A rejected
// image is erased and the ROM waits for the next one. Everything is printed before "BOOT": the UART
// receiver has no overrun protection, so the host starts sending only when it sees BOOT.
// Until 2026-12 this was a plain UART loader of 256 bytes (from github.com/putnik47/arty35t-picorv32).
#include <stdint.h>
#include "board.h"
#include "../../soc/mldsa_regs.h"
#include "../../soc/fw_mldsa/mldsa.h"
#include "../../soc/fw_slhdsa/slhdsa.h"
#include "boot_key.h"              // boot_pk, boot_slh_pk, BOOT_KEY_ID, BOOT_SLH_KEY_ID (host/boot_keygen.py)

#define APP_ADDR     0x6000u
#define APP_MAX      0xC000u       // up to 0x12000, where the variables of this ROM start (link_boot.ld)
#define MAGIC        0x32425344u   // "DSB2"
#define MIN_VERSION  1u            // anti-rollback: images below this version are refused
#define CTX          "mldsa-fpga secure boot"
#define CTX_LEN      (sizeof CTX - 1)

typedef void (*entry_fn)(void);
static uint8_t sig[MLDSA_SIG_LEN], slh_sig[SLH_SIG_LEN];
static uint8_t pre[2 + CTX_LEN + 16];      // M' = 0x00 || len(ctx) || ctx || header || application

static void putdec(uint32_t v)
{
    char b[11];
    int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) uart_putc(b[--n]);
}
static uint32_t get_u32(void)
{
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) v |= (uint32_t)uart_getc_block() << (8 * i);
    return v;
}
// after a bad header the length is unknown: drop input until the line has been quiet for 0.2 s
static void drain(void)
{
    uint32_t t = cycles();
    while (cycles() - t < 20000000u)
        if (uart_getc() >= 0) t = cycles();
}
static void reject(const char *why, uint8_t *img, uint32_t len)
{
    for (uint32_t i = 0; i < len; i++) img[i] = 0;
    GPIO = 0x9;
    uart_puts("REJECTED: "); uart_puts(why); uart_puts("\r\n");
}

int main(void)
{
    uint8_t *img = (uint8_t *)APP_ADDR;
    for (;;) {
        GPIO = 0x1;
        uart_puts("secure boot: " MLDSA_NAME " key " BOOT_KEY_ID " and " SLH_NAME " key " BOOT_SLH_KEY_ID
                  ", minimum version ");
        putdec(MIN_VERSION);
        uart_puts("\r\nBOOT\r\n");

        uint32_t hdr[4];
        for (int i = 0; i < 4; i++) hdr[i] = get_u32();
        uint32_t version = hdr[1], len = hdr[3];
        if (hdr[0] != MAGIC || hdr[2] != APP_ADDR || len == 0 || len > APP_MAX) {
            drain();
            reject("bad header", img, 0);
            continue;
        }
        GPIO = 0x3;
        for (uint32_t i = 0; i < len; i++) img[i] = uart_getc_block();
        for (uint32_t i = 0; i < MLDSA_SIG_LEN; i++) sig[i] = uart_getc_block();
        for (uint32_t i = 0; i < SLH_SIG_LEN; i++) slh_sig[i] = uart_getc_block();

        pre[0] = 0;
        pre[1] = CTX_LEN;
        for (uint32_t i = 0; i < CTX_LEN; i++) pre[2 + i] = CTX[i];
        for (uint32_t i = 0; i < 16; i++) pre[2 + CTX_LEN + i] = ((const uint8_t *)hdr)[i];

        GPIO = 0x7;
        uint32_t t0 = cycles();
        int ok = mldsa_verify_pre(boot_pk, pre, sizeof pre, img, len, sig);
        uint32_t dt = cycles() - t0;
        if (!ok) { reject(MLDSA_NAME " signature", img, len); continue; }
        t0 = cycles();
        ok = slh_verify_pre(boot_slh_pk, pre, sizeof pre, img, len, slh_sig);
        uint32_t dt2 = cycles() - t0;
        if (!ok) { reject(SLH_NAME " signature", img, len); continue; }
        if (version < MIN_VERSION) { reject("version below the minimum (rollback)", img, len); continue; }

        uart_puts("VERIFIED " MLDSA_NAME " ("); putdec(dt); uart_puts(" cycles) and " SLH_NAME " (");
        putdec(dt2); uart_puts(" cycles): version "); putdec(version);
        uart_puts(", "); putdec(len); uart_puts(" bytes\r\nRUN\r\n");
        GPIO = 0xF;
        __asm__ volatile (".word 0x0000100F" ::: "memory");    // fence.i: the I-cache must not hold old code
        ((entry_fn)APP_ADDR)();
    }
}
