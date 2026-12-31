// SPDX-License-Identifier: GPL-3.0-or-later
// Userspace Xilinx AXI Quad SPI (BAR0 + 0x0000) Micron MT25QU128 flash verifier & programmer.
//
// Safety invariants:
//   1. Atomic pre-filled FIFO transactions (<= 200 bytes < 256-byte core FIFO depth while
//      MASTER_TRANSACTION_INHIBIT=1) prevent SPI CS# underrun or RX FIFO overflow under OS jitter.
//   2. Issues double 0x9F Read JEDEC ID after core soft-reset (per Xilinx AR / PG153 startup
//      3-clock quirk) and requires exact Micron MT25QU128 1.8V 128Mb ID (0x20 0xBB 0x18).
//   3. Supports both Intel HEX (.mcs) and raw binary (.bin) images with full record checksum checks.
//   4. Program mode erases 64 KiB sectors (0xD8), programs 128-byte half-pages (0x02), checks
//      Micron Flag Status Register (0x70) after every erase/program, and performs a 100% full-image
//      byte-for-byte + SHA-256 readback verification before returning 0.

#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define FLASH_SIZE_BYTES (16u * 1024u * 1024u)
#define SECTOR_SIZE      (64u * 1024u)

#define XSPI_SRR_OFF     0x40u
#define XSPI_SRR_VAL     0x0000000Au
#define XSPI_SPICR_OFF   0x60u
#define XSPI_SPISR_OFF   0x64u
#define XSPI_DTR_OFF     0x68u
#define XSPI_DRR_OFF     0x6Cu
#define XSPI_SPISSR_OFF  0x70u

#define SPICR_INHIBIT    (1u << 8)
#define SPICR_RX_RST     (1u << 6)
#define SPICR_TX_RST     (1u << 5)
#define SPICR_MASTER     (1u << 2)
#define SPICR_SPE        (1u << 1)
#define SPICR_BASE       (SPICR_INHIBIT | SPICR_MASTER | SPICR_SPE)

#define SPISR_RX_EMPTY   (1u << 0)
#define SPISR_TX_EMPTY   (1u << 2)
#define SPISR_TX_FULL    (1u << 3)
#define SPISR_ERR_MASK   0x000007D0u

// --- Minimal self-contained SHA-256 (FIPS 180-4) ---
typedef struct {
    uint32_t state[8];
    uint64_t bitcount;
    uint8_t  buf[64];
} sha256_ctx_t;

static const uint32_t K256[64] = {
    0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
    0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
    0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
    0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
    0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
    0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
    0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
    0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
};

static inline uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32u - n)); }

static void sha256_transform(sha256_ctx_t *ctx, const uint8_t data[64]) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++) {
        w[i] = ((uint32_t)data[i*4] << 24) | ((uint32_t)data[i*4+1] << 16) |
               ((uint32_t)data[i*4+2] << 8) | (uint32_t)data[i*4+3];
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i-15], 7) ^ rotr32(w[i-15], 18) ^ (w[i-15] >> 3);
        uint32_t s1 = rotr32(w[i-2], 17) ^ rotr32(w[i-2], 19) ^ (w[i-2] >> 10);
        w[i] = w[i-16] + s0 + w[i-7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + K256[i] + w[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_compute(const uint8_t *data, size_t len, char hex_out[65]) {
    sha256_ctx_t ctx = {
        .state = {0x6a09e667u,0xbb67ae85u,0x3c6ef372u,0xa54ff53au,0x510e527fu,0x9b05688cu,0x1f83d9abu,0x5be0cd19u},
        .bitcount = 0
    };
    size_t idx = 0;
    for (size_t i = 0; i < len; i++) {
        ctx.buf[idx++] = data[i];
        if (idx == 64) {
            sha256_transform(&ctx, ctx.buf);
            ctx.bitcount += 512;
            idx = 0;
        }
    }
    ctx.bitcount += (uint64_t)idx * 8u;
    ctx.buf[idx++] = 0x80u;
    if (idx > 56) {
        while (idx < 64) ctx.buf[idx++] = 0;
        sha256_transform(&ctx, ctx.buf);
        idx = 0;
    }
    while (idx < 56) ctx.buf[idx++] = 0;
    for (int i = 0; i < 8; i++) ctx.buf[56 + i] = (uint8_t)(ctx.bitcount >> (56 - i * 8));
    sha256_transform(&ctx, ctx.buf);
    for (int i = 0; i < 8; i++) snprintf(hex_out + i * 8, 9, "%08x", ctx.state[i]);
    hex_out[64] = '\0';
}

// --- MMIO helpers ---
static inline uint32_t rd32(volatile uint8_t *base, uint32_t off) {
    uint32_t v = *(volatile uint32_t *)(base + off);
    __sync_synchronize();
    return v;
}

static inline void wr32(volatile uint8_t *base, uint32_t off, uint32_t v) {
    __sync_synchronize();
    *(volatile uint32_t *)(base + off) = v;
    __sync_synchronize();
}

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static bool spi_soft_reset(volatile uint8_t *regs) {
    wr32(regs, XSPI_SRR_OFF, XSPI_SRR_VAL);
    double dl = now_sec() + 0.5;
    while ((rd32(regs, XSPI_SPISR_OFF) & SPISR_TX_FULL) != 0) {
        if (now_sec() > dl) {
            fprintf(stderr, "ERROR: AXI Quad SPI soft reset timed out (SPISR=0x%08x)\n", rd32(regs, XSPI_SPISR_OFF));
            return false;
        }
    }
    wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
    wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
    return true;
}

// Atomic pre-filled FIFO transaction (len <= 240 <= 256-byte FIFO depth).
// Note: Do NOT pulse SPICR_TX_RST/RX_RST between transactions — s_axi_aclk (250 MHz) is faster
// than ext_spi_clk (100 MHz), so an async FIFO reset pulse races the first DTR write and swallows
// the opcode byte. spi_soft_reset() at init + full drain (TX_EMPTY & RX_EMPTY) per xfer keeps
// both FIFOs deterministically empty, matching Chester Gillon's xilinx_quad_spi.c.
static bool spi_xfer(volatile uint8_t *regs, const uint8_t *tx, uint8_t *rx, size_t len) {
    if (len == 0 || len > 240) {
        fprintf(stderr, "ERROR: invalid spi_xfer length %zu\n", len);
        return false;
    }

    for (size_t i = 0; i < len; i++) {
        wr32(regs, XSPI_DTR_OFF, tx ? tx[i] : 0xFFu);
    }

    wr32(regs, XSPI_SPISSR_OFF, ~1u);
    wr32(regs, XSPI_SPICR_OFF, SPICR_MASTER | SPICR_SPE); // clear INHIBIT -> burst clocks out atomically

    size_t rx_got = 0;
    double dl = now_sec() + 0.5;
    uint32_t sr = 0;
    while (true) {
        sr = rd32(regs, XSPI_SPISR_OFF);
        while (rx_got < len && (sr & SPISR_RX_EMPTY) == 0) {
            uint8_t b = (uint8_t)rd32(regs, XSPI_DRR_OFF);
            if (rx) rx[rx_got] = b;
            rx_got++;
            sr = rd32(regs, XSPI_SPISR_OFF);
        }
        if ((sr & SPISR_ERR_MASK) != 0) {
            wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
            wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
            fprintf(stderr, "ERROR: AXI Quad SPI error SPISR=0x%08x (opcode=0x%02x)\n", sr, tx ? tx[0] : 0xFF);
            return false;
        }
        if (rx_got == len && (sr & SPISR_TX_EMPTY) != 0 && (sr & SPISR_RX_EMPTY) != 0) {
            break;
        }
        if (now_sec() > dl) {
            wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
            wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
            fprintf(stderr, "ERROR: spi_xfer timeout rx_got=%zu/%zu SPISR=0x%08x\n", rx_got, len, sr);
            return false;
        }
    }

    wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
    wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
    return true;
}

static bool spi_cmd1(volatile uint8_t *regs, uint8_t opc) {
    return spi_xfer(regs, &opc, NULL, 1);
}

static bool spi_read_reg8(volatile uint8_t *regs, uint8_t opc, uint8_t *val_out) {
    uint8_t tx[2] = {opc, 0xFFu};
    uint8_t rx[2] = {0, 0};
    if (!spi_xfer(regs, tx, rx, 2)) return false;
    *val_out = rx[1];
    return true;
}

static bool spi_init_and_check_mt25qu128(volatile uint8_t *regs) {
    if (!spi_soft_reset(regs)) return false;

    uint8_t tx[4] = {0x9Fu, 0xFFu, 0xFFu, 0xFFu};
    uint8_t rx1[4] = {0}, rx2[4] = {0};
    if (!spi_xfer(regs, tx, rx1, 4)) return false; // Dummy first op per Xilinx STARTUPE3 3-clock quirk
    if (!spi_xfer(regs, tx, rx2, 4)) return false;

    printf("JEDEC_ID: pass1=%02x:%02x:%02x pass2=%02x:%02x:%02x\n",
           rx1[1], rx1[2], rx1[3], rx2[1], rx2[2], rx2[3]);
    if (rx2[1] != 0x20u || rx2[2] != 0xBBu || rx2[3] != 0x18u) {
        fprintf(stderr, "ERROR: Expected Micron MT25QU128 (20:bb:18), got %02x:%02x:%02x\n",
                rx2[1], rx2[2], rx2[3]);
        return false;
    }
    uint8_t sr = 0, fsr = 0;
    if (!spi_read_reg8(regs, 0x05u, &sr) || !spi_read_reg8(regs, 0x70u, &fsr)) return false;
    printf("FLASH_REGS: SR=0x%02x FSR=0x%02x\n", sr, fsr);
    if ((sr & 0x5Cu) != 0) {
        fprintf(stderr, "ERROR: MT25QU128 block protection bits non-zero (SR=0x%02x)\n", sr);
        return false;
    }
    return true;
}

static bool spi_read_range(volatile uint8_t *regs, uint32_t addr, uint8_t *out, size_t len) {
    if (addr + len > FLASH_SIZE_BYTES) return false;
    uint8_t tx[4 + 192];
    uint8_t rx[4 + 192];
    memset(tx, 0xFF, sizeof(tx));
    size_t done = 0;
    while (done < len) {
        size_t chunk = (len - done > 192) ? 192 : (len - done);
        uint32_t cur = addr + (uint32_t)done;
        tx[0] = 0x03u; // Standard 24-bit Read (0 dummy cycles, <=54 MHz; core SCK = 50 MHz)
        tx[1] = (uint8_t)((cur >> 16) & 0xFFu);
        tx[2] = (uint8_t)((cur >> 8)  & 0xFFu);
        tx[3] = (uint8_t)(cur & 0xFFu);
        if (!spi_xfer(regs, tx, rx, 4 + chunk)) return false;
        memcpy(out + done, rx + 4, chunk);
        done += chunk;
    }
    return true;
}

static bool spi_wait_ready(volatile uint8_t *regs, double timeout_s, uint8_t fsr_err_mask, const char *what, uint32_t addr) {
    double dl = now_sec() + timeout_s;
    while (true) {
        uint8_t sr = 0, fsr = 0;
        if (!spi_read_reg8(regs, 0x05u, &sr)) return false;
        if (!spi_read_reg8(regs, 0x70u, &fsr)) return false;
        if ((sr & 0x01u) == 0 && (fsr & 0x80u) != 0) {
            if ((fsr & fsr_err_mask) != 0) {
                fprintf(stderr, "ERROR: %s failed at 0x%06x: SR=0x%02x FSR=0x%02x\n", what, addr, sr, fsr);
                return false;
            }
            return true;
        }
        if (now_sec() > dl) {
            fprintf(stderr, "ERROR: %s timeout at 0x%06x: SR=0x%02x FSR=0x%02x\n", what, addr, sr, fsr);
            return false;
        }
    }
}

static bool spi_wren(volatile uint8_t *regs) {
    if (!spi_cmd1(regs, 0x06u)) return false;
    uint8_t sr = 0;
    if (!spi_read_reg8(regs, 0x05u, &sr)) return false;
    if ((sr & 0x02u) == 0) {
        fprintf(stderr, "ERROR: WREN did not set WEL (SR=0x%02x)\n", sr);
        return false;
    }
    return true;
}

// --- Load .mcs (Intel HEX) or raw .bin into a 16 MiB 0xFF-initialized buffer ---
static int hex_byte(const char *p) {
    int hi = isdigit((unsigned char)p[0]) ? p[0] - '0' : (tolower((unsigned char)p[0]) - 'a' + 10);
    int lo = isdigit((unsigned char)p[1]) ? p[1] - '0' : (tolower((unsigned char)p[1]) - 'a' + 10);
    if (hi < 0 || hi > 15 || lo < 0 || lo > 15) return -1;
    return (hi << 4) | lo;
}

static bool load_flash_image(const char *path, uint8_t **buf_out, size_t *len_out) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        return false;
    }
    uint8_t *img = malloc(FLASH_SIZE_BYTES);
    if (!img) { fclose(f); return false; }
    memset(img, 0xFF, FLASH_SIZE_BYTES);

    int first_ch = fgetc(f);
    rewind(f);

    size_t max_end = 0;
    if (first_ch == ':') {
        char line[1024];
        uint32_t upper = 0;
        bool eof_seen = false;
        size_t line_no = 0;
        while (fgets(line, sizeof(line), f)) {
            line_no++;
            if (line[0] != ':') continue;
            int cnt  = hex_byte(line + 1);
            int ah   = hex_byte(line + 3);
            int al   = hex_byte(line + 5);
            int type = hex_byte(line + 7);
            if (cnt < 0 || ah < 0 || al < 0 || type < 0) {
                fprintf(stderr, "ERROR: malformed MCS header at line %zu\n", line_no);
                free(img); fclose(f); return false;
            }
            uint8_t sum = (uint8_t)(cnt + ah + al + type);
            uint8_t rec[256];
            for (int i = 0; i < cnt; i++) {
                int b = hex_byte(line + 9 + i * 2);
                if (b < 0) { free(img); fclose(f); return false; }
                rec[i] = (uint8_t)b;
                sum = (uint8_t)(sum + b);
            }
            int cks = hex_byte(line + 9 + cnt * 2);
            if (cks < 0 || (uint8_t)(sum + cks) != 0) {
                fprintf(stderr, "ERROR: MCS checksum failure at line %zu\n", line_no);
                free(img); fclose(f); return false;
            }
            uint32_t addr16 = ((uint32_t)ah << 8) | (uint32_t)al;
            if (type == 0x00) {
                uint32_t full_addr = upper + addr16;
                if (full_addr + (uint32_t)cnt > FLASH_SIZE_BYTES) {
                    fprintf(stderr, "ERROR: MCS address 0x%x exceeds 16 MiB\n", full_addr);
                    free(img); fclose(f); return false;
                }
                memcpy(img + full_addr, rec, (size_t)cnt);
                if (full_addr + (size_t)cnt > max_end) max_end = full_addr + (size_t)cnt;
            } else if (type == 0x04 && cnt == 2) {
                upper = (((uint32_t)rec[0] << 8) | (uint32_t)rec[1]) << 16;
            } else if (type == 0x01) {
                eof_seen = true;
                break;
            }
        }
        if (!eof_seen || max_end < 65536) {
            fprintf(stderr, "ERROR: incomplete MCS image %s (eof=%d max_end=%zu)\n", path, eof_seen, max_end);
            free(img); fclose(f); return false;
        }
    } else {
        max_end = fread(img, 1, FLASH_SIZE_BYTES, f);
        if (max_end < 65536 || ferror(f)) {
            fprintf(stderr, "ERROR: binary image %s too small (%zu bytes)\n", path, max_end);
            free(img); fclose(f); return false;
        }
    }
    fclose(f);

    // Confirm Xilinx sync word AA 99 55 66 exists in first 4 KiB
    bool sync_found = false;
    for (size_t i = 0; i + 4 <= 4096 && i + 4 <= max_end; i++) {
        if (img[i] == 0xAAu && img[i+1] == 0x99u && img[i+2] == 0x55u && img[i+3] == 0x66u) {
            sync_found = true;
            break;
        }
    }
    if (!sync_found) {
        fprintf(stderr, "ERROR: Xilinx sync word AA 99 55 66 not found in %s!\n", path);
        free(img);
        return false;
    }

    *buf_out = img;
    *len_out = max_end;
    return true;
}

int main(int argc, char **argv) {
    if (argc != 4 || (strcmp(argv[1], "verify-prefix") != 0 && strcmp(argv[1], "program-and-verify") != 0)) {
        fprintf(stderr, "Usage: %s <verify-prefix|program-and-verify> <bar0_dev_or_resource0> <image.mcs|image.bin>\n", argv[0]);
        return 2;
    }
    const char *mode     = argv[1];
    const char *bar0_dev = argv[2];
    const char *img_path = argv[3];

    uint8_t *img = NULL;
    size_t img_len = 0;
    if (!load_flash_image(img_path, &img, &img_len)) return 1;

    char img_sha[65];
    sha256_compute(img, img_len, img_sha);
    printf("IMAGE_LOADED: path=%s bytes=%zu sha256=%s\n", img_path, img_len, img_sha);

    int fd = open(bar0_dev, O_RDWR | O_SYNC);
    if (fd < 0) {
        perror(bar0_dev);
        free(img);
        return 1;
    }
    volatile uint8_t *bar0 = mmap(NULL, 32768, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (bar0 == MAP_FAILED) {
        perror("mmap BAR0");
        close(fd);
        free(img);
        return 1;
    }

    if (!spi_init_and_check_mt25qu128(bar0)) {
        munmap((void *)bar0, 32768);
        close(fd);
        free(img);
        return 1;
    }

    if (strcmp(mode, "verify-prefix") == 0) {
        const size_t n = 65536;
        uint8_t *rd = malloc(n);
        double t0 = now_sec();
        if (!rd || !spi_read_range(bar0, 0, rd, n)) {
            fprintf(stderr, "ERROR: 64 KiB prefix read failed\n");
            free(rd); munmap((void *)bar0, 32768); close(fd); free(img);
            return 1;
        }
        double dt = now_sec() - t0;
        for (size_t i = 0; i < n; i++) {
            if (rd[i] != img[i]) {
                fprintf(stderr, "ERROR: 64 KiB prefix mismatch at byte 0x%zx: flash=0x%02x expected=0x%02x\n",
                        i, rd[i], img[i]);
                free(rd); munmap((void *)bar0, 32768); close(fd); free(img);
                return 1;
            }
        }
        char pfx_sha[65];
        sha256_compute(rd, n, pfx_sha);
        printf("VERIFY_PREFIX_64K_EXACT_PASS: dt=%.3fs (%.2f MB/s) sha256=%s\n",
               dt, (double)n / (dt * 1e6), pfx_sha);
        free(rd);
        munmap((void *)bar0, 32768);
        close(fd);
        free(img);
        return 0;
    }

    // --- program-and-verify mode ---
    if (!spi_cmd1(bar0, 0x50u)) { // Clear Flag Status Register
        munmap((void *)bar0, 32768); close(fd); free(img); return 1;
    }

    uint32_t num_sectors = (uint32_t)((img_len + SECTOR_SIZE - 1u) / SECTOR_SIZE);
    printf("ERASING: %u x 64 KiB sectors (%u bytes)...\n", num_sectors, num_sectors * SECTOR_SIZE);
    fflush(stdout);
    double t_erase0 = now_sec();
    for (uint32_t s = 0; s < num_sectors; s++) {
        uint32_t saddr = s * SECTOR_SIZE;
        if (!spi_wren(bar0)) { munmap((void *)bar0, 32768); close(fd); free(img); return 1; }
        uint8_t cmd[4] = {
            0xD8u,
            (uint8_t)((saddr >> 16) & 0xFFu),
            (uint8_t)((saddr >> 8)  & 0xFFu),
            (uint8_t)(saddr & 0xFFu)
        };
        if (!spi_xfer(bar0, cmd, NULL, 4) ||
            !spi_wait_ready(bar0, 5.0, 0x3Au, "64K sector erase", saddr)) {
            munmap((void *)bar0, 32768); close(fd); free(img); return 1;
        }
    }
    printf("ERASE_OK: %u sectors in %.2fs\n", num_sectors, now_sec() - t_erase0);
    fflush(stdout);

    printf("PROGRAMMING: %zu bytes in 128-byte atomic bursts...\n", img_len);
    fflush(stdout);
    double t_prog0 = now_sec();
    uint32_t written_chunks = 0;
    for (size_t off = 0; off < img_len; off += 128) {
        size_t chunk = (img_len - off > 128) ? 128 : (img_len - off);
        bool all_ff = true;
        for (size_t i = 0; i < chunk; i++) {
            if (img[off + i] != 0xFFu) { all_ff = false; break; }
        }
        if (all_ff) continue;

        if (!spi_wren(bar0)) { munmap((void *)bar0, 32768); close(fd); free(img); return 1; }
        uint8_t tx[4 + 128];
        tx[0] = 0x02u; // Standard 24-bit Page Program
        tx[1] = (uint8_t)((off >> 16) & 0xFFu);
        tx[2] = (uint8_t)((off >> 8)  & 0xFFu);
        tx[3] = (uint8_t)(off & 0xFFu);
        memcpy(tx + 4, img + off, chunk);
        if (!spi_xfer(bar0, tx, NULL, 4 + chunk) ||
            !spi_wait_ready(bar0, 1.0, 0x1Au, "128B page program", (uint32_t)off)) {
            munmap((void *)bar0, 32768); close(fd); free(img); return 1;
        }
        written_chunks++;
    }
    (void)spi_cmd1(bar0, 0x04u); // WRDI
    printf("PROGRAM_OK: %u non-FF chunks in %.2fs\n", written_chunks, now_sec() - t_prog0);
    fflush(stdout);

    // 100% full-image readback & SHA-256 verification
    printf("VERIFYING_FULL_READBACK: %zu bytes...\n", img_len);
    fflush(stdout);
    uint8_t *rb = malloc(img_len);
    if (!rb) { munmap((void *)bar0, 32768); close(fd); free(img); return 1; }
    double t_rd0 = now_sec();
    if (!spi_read_range(bar0, 0, rb, img_len)) {
        fprintf(stderr, "ERROR: full readback failed\n");
        free(rb); munmap((void *)bar0, 32768); close(fd); free(img); return 1;
    }
    double dt_rd = now_sec() - t_rd0;
    for (size_t i = 0; i < img_len; i++) {
        if (rb[i] != img[i]) {
            fprintf(stderr, "ERROR: FULL READBACK MISMATCH at 0x%zx: flash=0x%02x expected=0x%02x\n",
                    i, rb[i], img[i]);
            free(rb); munmap((void *)bar0, 32768); close(fd); free(img); return 1;
        }
    }
    char rb_sha[65];
    sha256_compute(rb, img_len, rb_sha);
    if (strcmp(rb_sha, img_sha) != 0) {
        fprintf(stderr, "ERROR: SHA-256 mismatch: want=%s got=%s\n", img_sha, rb_sha);
        free(rb); munmap((void *)bar0, 32768); close(fd); free(img); return 1;
    }
    printf("FULL_READBACK_SHA256_EXACT_PASS: bytes=%zu dt=%.2fs (%.2f MB/s) sha256=%s\n",
           img_len, dt_rd, (double)img_len / (dt_rd * 1e6), rb_sha);

    free(rb);
    munmap((void *)bar0, 32768);
    close(fd);
    free(img);
    return 0;
}
