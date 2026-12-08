// Streaming access to the SHAKE / SHA3 accelerator, shared by the ML-DSA and ML-KEM firmware.
// Include after mldsa_regs.h.
//
// Input goes to SHAKE in 8-byte words, and the final word (0 to 8 bytes) carries the 'last' flag. Since
// sh_absorb cannot know whether more data follows, it always keeps the last 1 to 8 bytes it was given in
// sh_in and pushes them only when more data comes or at sh_finish. Everything before that goes straight
// from memory: by DMA (accel_dma.sv) for a long word-aligned block in the RAM, otherwise word by word by
// the CPU. The DMA cannot reach DDR3 (board), so data there always takes the CPU path.
// Output: sh_byte for single bytes, sh_read copies whole 8-byte words when it can.
#ifndef SHAKE_IO_H
#define SHAKE_IO_H
#include <stdint.h>

#define SH_DMA_MIN   64u                 // shorter blocks are not worth starting the DMA
#define SH_DMA_MAX   4088u               // DMA length field: 12 bits, kept a multiple of 8

static uint8_t  sh_in[8], sh_out[8];
static uint32_t sh_in_n, sh_out_pos;

static void sh_start(int mode)
{
    REG(SHAKE_CTRL) = 1 | (mode << 1);
    sh_in_n = 0;
    sh_out_pos = 8;
}

static void sh_push(int last)
{
    uint32_t lo = 0, hi = 0;
    for (uint32_t i = 0; i < sh_in_n; i++) {
        if (i < 4) lo |= (uint32_t)sh_in[i] << (8 * i);
        else       hi |= (uint32_t)sh_in[i] << (8 * (i - 4));
    }
    while (!(REG(SHAKE_STAT) & 1)) ;
    REG(SHAKE_IN_LO) = lo;
    REG(SHAKE_IN_HI) = hi;
    REG(SHAKE_PUSH) = sh_in_n | (last << 8);
    sh_in_n = 0;
}

static inline uint32_t sh_ld32(const uint8_t *p)          // little-endian load, any alignment
{
    if (((uintptr_t)p & 3) == 0) return *(const uint32_t *)p;
    return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

// the DMA reads word-aligned data in the RAM below 0x1000_0000 (BRAM on the board)
static inline int sh_dma_ok(const uint8_t *p)
{
    return ((uintptr_t)p & 3) == 0 && ((uintptr_t)p & ~IO_BIT) < 0x10000000u;
}

static void sh_absorb(const uint8_t *p, uint32_t n)
{
    while (n) {
        if (sh_in_n == 8) sh_push(0);                       // more data follows: the held word can go
        if (sh_in_n == 0 && n > 8) {
            uint32_t m = (n - 1) & ~7u;                     // whole words, keeping 1..8 bytes back
            if (m >= SH_DMA_MIN && sh_dma_ok(p)) {
                if (m > SH_DMA_MAX) m = SH_DMA_MAX;
                dma_run(p, DMA_MEM2SHAKE | (m << 16));
            } else {
                m = 8;
                uint32_t lo = sh_ld32(p), hi = sh_ld32(p + 4);
                while (!(REG(SHAKE_STAT) & 1)) ;
                REG(SHAKE_IN_LO) = lo;
                REG(SHAKE_IN_HI) = hi;
                REG(SHAKE_PUSH) = 8;
            }
            p += m;
            n -= m;
            continue;
        }
        sh_in[sh_in_n++] = *p++;
        n--;
    }
}

static void sh_finish(void) { sh_push(1); }

static uint8_t sh_byte(void)
{
    if (sh_out_pos == 8) {
        while (!(REG(SHAKE_STAT) & 2)) ;
        uint32_t lo = REG(SHAKE_OUT_LO), hi = REG(SHAKE_OUT_HI);
        REG(SHAKE_POP) = 1;
        for (int i = 0; i < 4; i++) { sh_out[i] = lo >> (8 * i); sh_out[i + 4] = hi >> (8 * i); }
        sh_out_pos = 0;
    }
    return sh_out[sh_out_pos++];
}

__attribute__((unused)) static void sh_read(uint8_t *o, uint32_t n)
{
    while (n && sh_out_pos != 8) { *o++ = sh_byte(); n--; }
    for (; n >= 8; n -= 8, o += 8) {                        // whole output words straight to memory
        while (!(REG(SHAKE_STAT) & 2)) ;
        uint32_t lo = REG(SHAKE_OUT_LO), hi = REG(SHAKE_OUT_HI);
        REG(SHAKE_POP) = 1;
        if (((uintptr_t)o & 3) == 0) {
            ((uint32_t *)o)[0] = lo;
            ((uint32_t *)o)[1] = hi;
        } else {
            for (int i = 0; i < 4; i++) { o[i] = lo >> (8 * i); o[i + 4] = hi >> (8 * i); }
        }
    }
    while (n--) *o++ = sh_byte();
}
#endif
