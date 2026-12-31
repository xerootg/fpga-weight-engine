// SPDX-License-Identifier: GPL-3.0-or-later
// Userspace UltraScale+ ICAPE3 IPROG zero-reboot QSPI hot-reload utility (BAR0 + 0x5040..0x5050).
//
// Safety & PCIe invariants:
//   1. Pre-flight verifies ICAPE3 AVAIL=1 and reads 4 KiB from Micron MT25QU128 (BAR0 + 0x0000)
//      at WBSTAR to confirm JEDEC ID 20:bb:18 and Xilinx sync word AA 99 55 66 before arming.
//   2. Refuses to trigger if any kernel driver (e.g. xdma) is still bound to the endpoint.
//   3. Discovers parent PCIe root port dynamically from sysfs, walks PCIe standard (0x10) and
//      extended AER (0x0001) capabilities, and masks transient DLP/SDES + RxErr/ReplayTimeout
//      only around the planned link drop (always clearing sticky RW1C bits before restoring).
//   4. Arms the 78.125 MHz freerun_clk hardware countdown (default 350 ms), immediately unmaps
//      BAR0 and writes "1" to sysfs `remove` (< 1 ms), waits for 51 MHz SPIx4 reload + DDR4 MIG
//      calibration, rescans PCIe, and verifies Gen3 x8 + MIG_STATUS=0xA501 + BOOTSTS.INTERNAL_PROG_0=1.

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define BAR0_MAP_BYTES       32768u
#define FLASH_SIZE_BYTES     (16u * 1024u * 1024u)

#define BAR0_SPI_BASE        0x0000u
#define BAR0_USR_ACCESS_OFF  0x2000u
#define BAR0_DNA_BASE        0x3000u
#define BAR0_QSFP_BASE       0x5000u
#define BAR0_FWE_BASE        0x6000u

#define QSFP_CORE_ID_OFF     (BAR0_QSFP_BASE + 0x000u)
#define QSFP_MIG_STAT_OFF    (BAR0_QSFP_BASE + 0x00Cu)
#define QSFP_ICAP_WBSTAR_OFF (BAR0_QSFP_BASE + 0x040u)
#define QSFP_ICAP_UNLOCK_OFF (BAR0_QSFP_BASE + 0x044u)
#define QSFP_ICAP_CTRL_OFF   (BAR0_QSFP_BASE + 0x048u)
#define QSFP_ICAP_STATUS_OFF (BAR0_QSFP_BASE + 0x04Cu)
#define QSFP_ICAP_BOOT_OFF   (BAR0_QSFP_BASE + 0x050u)

#define QSFP_CORE_ID_MAGIC   0x51534650u
#define FWE_CORE_ID_MAGIC    0x46574531u
#define ICAP_UNLOCK_MAGIC    0x49505247u
#define ICAP_GO_HI16         0x474Fu

#define XSPI_SRR_OFF         0x40u
#define XSPI_SRR_VAL         0x0000000Au
#define XSPI_SPICR_OFF       0x60u
#define XSPI_SPISR_OFF       0x64u
#define XSPI_DTR_OFF         0x68u
#define XSPI_DRR_OFF         0x6Cu
#define XSPI_SPISSR_OFF      0x70u

#define SPICR_INHIBIT        (1u << 8)
#define SPICR_MASTER         (1u << 2)
#define SPICR_SPE            (1u << 1)
#define SPICR_BASE           (SPICR_INHIBIT | SPICR_MASTER | SPICR_SPE)

#define SPISR_RX_EMPTY       (1u << 0)
#define SPISR_TX_EMPTY       (1u << 2)
#define SPISR_TX_FULL        (1u << 3)
#define SPISR_ERR_MASK       0x000007D0u

#define PCI_COMMAND_OFF      0x04
#define PCI_STATUS_OFF       0x06
#define PCI_CAP_PTR_OFF      0x34
#define PCI_CMD_MEMORY       0x0002u
#define PCI_STATUS_CAP_LIST  0x0010u
#define PCI_CAP_ID_EXP       0x10u
#define PCI_EXT_CAP_ID_AER   0x0001u

// AER capability offsets & masks (PCIe Base Spec)
#define AER_UESTA_OFF        0x04
#define AER_UEMSK_OFF        0x08
#define AER_CESTA_OFF        0x10
#define AER_CEMSK_OFF        0x14
#define AER_UE_DLP           (1u << 4)
#define AER_UE_SDES          (1u << 5)
#define AER_CE_RXERR         (1u << 0)
#define AER_CE_REPLAY_TO     (1u << 12)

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

static void sleep_ms(unsigned int ms) {
    struct timespec req = {
        .tv_sec  = (time_t)(ms / 1000u),
        .tv_nsec = (long)(ms % 1000u) * 1000000L
    };
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
}

// --- PCI config-space helpers ---
static bool cfg_rd8(int fd, off_t off, uint8_t *v) {
    return pread(fd, v, 1, off) == 1;
}
static bool cfg_rd16(int fd, off_t off, uint16_t *v) {
    uint8_t b[2];
    if (pread(fd, b, 2, off) != 2) return false;
    *v = (uint16_t)b[0] | ((uint16_t)b[1] << 8);
    return true;
}
static bool cfg_wr16(int fd, off_t off, uint16_t v) {
    uint8_t b[2] = {(uint8_t)(v & 0xFFu), (uint8_t)((v >> 8) & 0xFFu)};
    return pwrite(fd, b, 2, off) == 2;
}
static bool cfg_rd32(int fd, off_t off, uint32_t *v) {
    uint8_t b[4];
    if (pread(fd, b, 4, off) != 4) return false;
    *v = (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
    return true;
}
static bool cfg_wr32(int fd, off_t off, uint32_t v) {
    uint8_t b[4] = {
        (uint8_t)(v & 0xFFu),
        (uint8_t)((v >> 8) & 0xFFu),
        (uint8_t)((v >> 16) & 0xFFu),
        (uint8_t)((v >> 24) & 0xFFu)
    };
    return pwrite(fd, b, 4, off) == 4;
}

static int find_pci_cap(int cfg_fd, uint8_t want_id) {
    uint16_t st = 0;
    if (!cfg_rd16(cfg_fd, PCI_STATUS_OFF, &st) || !(st & PCI_STATUS_CAP_LIST)) return -1;
    uint8_t ptr = 0;
    if (!cfg_rd8(cfg_fd, PCI_CAP_PTR_OFF, &ptr)) return -1;
    ptr &= 0xFCu;
    for (int guard = 0; guard < 48 && ptr >= 0x40u; guard++) {
        uint8_t cid = 0, nxt = 0;
        if (!cfg_rd8(cfg_fd, ptr, &cid) || !cfg_rd8(cfg_fd, ptr + 1, &nxt)) return -1;
        if (cid == want_id) return (int)ptr;
        ptr = nxt & 0xFCu;
    }
    return -1;
}

static int find_pcie_ext_cap(int cfg_fd, uint16_t want_id) {
    uint32_t hdr = 0;
    int off = 0x100;
    for (int guard = 0; guard < 96 && off >= 0x100 && off <= 0xFFC; guard++) {
        if (!cfg_rd32(cfg_fd, off, &hdr) || hdr == 0 || hdr == 0xFFFFFFFFu) return -1;
        if ((uint16_t)(hdr & 0xFFFFu) == want_id) return off;
        off = (int)((hdr >> 20) & 0xFFCu);
    }
    return -1;
}

// --- Non-destructive MT25QU128 sync-word pre-flight check via BAR0 + 0x0000 ---
static bool spi_xfer(volatile uint8_t *regs, const uint8_t *tx, uint8_t *rx, size_t len) {
    if (len == 0 || len > 240) return false;
    for (size_t i = 0; i < len; i++) {
        wr32(regs, XSPI_DTR_OFF, tx ? tx[i] : 0xFFu);
    }
    wr32(regs, XSPI_SPISSR_OFF, ~1u);
    wr32(regs, XSPI_SPICR_OFF, SPICR_MASTER | SPICR_SPE);

    size_t rx_got = 0;
    double dl = now_sec() + 0.5;
    while (true) {
        uint32_t sr = rd32(regs, XSPI_SPISR_OFF);
        while (rx_got < len && (sr & SPISR_RX_EMPTY) == 0) {
            uint8_t b = (uint8_t)rd32(regs, XSPI_DRR_OFF);
            if (rx) rx[rx_got] = b;
            rx_got++;
            sr = rd32(regs, XSPI_SPISR_OFF);
        }
        if ((sr & SPISR_ERR_MASK) != 0) {
            wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
            wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
            return false;
        }
        if (rx_got == len && (sr & SPISR_TX_EMPTY) != 0 && (sr & SPISR_RX_EMPTY) != 0) break;
        if (now_sec() > dl) {
            wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
            wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
            return false;
        }
    }
    wr32(regs, XSPI_SPICR_OFF, SPICR_BASE);
    wr32(regs, XSPI_SPISSR_OFF, 0xFFFFFFFFu);
    return true;
}

static bool preflight_verify_flash_sync(volatile uint8_t *bar0, uint32_t wbstar_addr) {
    if (wbstar_addr + 4096u > FLASH_SIZE_BYTES) {
        fprintf(stderr, "ERROR: WBSTAR 0x%08x exceeds 16 MiB MT25QU128 range\n", wbstar_addr);
        return false;
    }
    wr32(bar0, BAR0_SPI_BASE + XSPI_SRR_OFF, XSPI_SRR_VAL);
    double dl = now_sec() + 0.5;
    while ((rd32(bar0, BAR0_SPI_BASE + XSPI_SPISR_OFF) & SPISR_TX_FULL) != 0) {
        if (now_sec() > dl) {
            fprintf(stderr, "ERROR: AXI Quad SPI soft-reset timeout\n");
            return false;
        }
    }
    wr32(bar0, BAR0_SPI_BASE + XSPI_SPISSR_OFF, 0xFFFFFFFFu);
    wr32(bar0, BAR0_SPI_BASE + XSPI_SPICR_OFF, SPICR_BASE);

    uint8_t id_tx[4] = {0x9Fu, 0xFFu, 0xFFu, 0xFFu};
    uint8_t id_rx1[4] = {0}, id_rx2[4] = {0};
    if (!spi_xfer(bar0 + BAR0_SPI_BASE, id_tx, id_rx1, 4) ||
        !spi_xfer(bar0 + BAR0_SPI_BASE, id_tx, id_rx2, 4)) {
        fprintf(stderr, "ERROR: Failed to read QSPI JEDEC ID via BAR0+0x0000\n");
        return false;
    }
    if (id_rx2[1] != 0x20u || id_rx2[2] != 0xBBu || id_rx2[3] != 0x18u) {
        fprintf(stderr, "ERROR: Expected Micron MT25QU128 (20:bb:18), got %02x:%02x:%02x\n",
                id_rx2[1], id_rx2[2], id_rx2[3]);
        return false;
    }

    uint8_t hdr[4096];
    uint8_t tx[4 + 192], rx[4 + 192];
    memset(tx, 0xFF, sizeof(tx));
    size_t done = 0;
    while (done < sizeof(hdr)) {
        size_t chunk = (sizeof(hdr) - done > 192) ? 192 : (sizeof(hdr) - done);
        uint32_t cur = wbstar_addr + (uint32_t)done;
        tx[0] = 0x03u;
        tx[1] = (uint8_t)((cur >> 16) & 0xFFu);
        tx[2] = (uint8_t)((cur >> 8)  & 0xFFu);
        tx[3] = (uint8_t)(cur & 0xFFu);
        if (!spi_xfer(bar0 + BAR0_SPI_BASE, tx, rx, 4 + chunk)) {
            fprintf(stderr, "ERROR: Failed reading flash header at 0x%06x\n", cur);
            return false;
        }
        memcpy(hdr + done, rx + 4, chunk);
        done += chunk;
    }

    size_t sync_off = SIZE_MAX;
    for (size_t i = 0; i + 4 <= sizeof(hdr); i++) {
        if (hdr[i] == 0xAAu && hdr[i+1] == 0x99u && hdr[i+2] == 0x55u && hdr[i+3] == 0x66u) {
            sync_off = i;
            break;
        }
    }
    if (sync_off == SIZE_MAX) {
        wr32(bar0, BAR0_SPI_BASE + XSPI_SRR_OFF, XSPI_SRR_VAL);
        fprintf(stderr, "ERROR: Refusing IPROG — no Xilinx sync word (AA 99 55 66) in flash[0x%06x..+4KiB]!\n",
                wbstar_addr);
        return false;
    }
    // Soft-reset AXI Quad SPI so STARTUPE3 releases CCLK/FCS_B/DQ[3:0] cleanly before IPROG.
    wr32(bar0, BAR0_SPI_BASE + XSPI_SRR_OFF, XSPI_SRR_VAL);
    printf("PREFLIGHT_FLASH_OK: jedec=20:bb:18 wbstar=0x%08x sync_word_offset=+0x%zx\n",
           wbstar_addr, sync_off);
    return true;
}

typedef struct {
    uint32_t usr_access;
    uint32_t dna[3];
    uint32_t qsfp_id;
    uint32_t fwe_id;
    uint32_t mig_stat;
    uint32_t icap_wbstar;
    uint32_t icap_status;
    uint32_t bootsts;
} card_snap_t;

static void read_card_snapshot(volatile uint8_t *bar0, card_snap_t *s) {
    s->usr_access  = rd32(bar0, BAR0_USR_ACCESS_OFF);
    s->dna[0]      = rd32(bar0, BAR0_DNA_BASE + 0x0u);
    s->dna[1]      = rd32(bar0, BAR0_DNA_BASE + 0x4u);
    s->dna[2]      = rd32(bar0, BAR0_DNA_BASE + 0x8u);
    s->qsfp_id     = rd32(bar0, QSFP_CORE_ID_OFF);
    s->fwe_id      = rd32(bar0, BAR0_FWE_BASE);
    s->mig_stat    = rd32(bar0, QSFP_MIG_STAT_OFF) & 0xFFFFu;
    s->icap_wbstar = rd32(bar0, QSFP_ICAP_WBSTAR_OFF);
    s->icap_status = rd32(bar0, QSFP_ICAP_STATUS_OFF);
    s->bootsts     = rd32(bar0, QSFP_ICAP_BOOT_OFF);
}

static void print_card_snapshot(const char *tag, const card_snap_t *s) {
    unsigned int avail         = s->icap_status & 1u;
    unsigned int prdone        = (s->icap_status >> 1) & 1u;
    unsigned int prerror       = (s->icap_status >> 2) & 1u;
    unsigned int bootsts_valid = (s->icap_status >> 3) & 1u;
    unsigned int valid_0       = s->bootsts & 1u;
    unsigned int fallback_0    = (s->bootsts >> 1) & 1u;
    unsigned int iprog_0       = (s->bootsts >> 2) & 1u;
    unsigned int err_0         = (s->bootsts >> 3) & 0xFu;

    printf("%s: usr_access=0x%08x dna=%08X%08X%08X fwe_id=0x%08x qsfp_id=0x%08x mig=0x%04x "
           "icap_status=0x%08x (avail=%u prdone=%u prerr=%u bvalid=%u) "
           "bootsts=0x%08x (VALID_0=%u INTERNAL_PROG_0=%u FALLBACK_0=%u ERR_0=0x%x)\n",
           tag, s->usr_access, s->dna[2], s->dna[1], s->dna[0],
           s->fwe_id, s->qsfp_id, s->mig_stat,
           s->icap_status, avail, prdone, prerror, bootsts_valid,
           s->bootsts, valid_0, iprog_0, fallback_0, err_0);
}

static bool ensure_pci_memory_space(const char *bdf) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/config", bdf);
    int fd = open(path, O_RDWR);
    if (fd < 0) {
        perror(path);
        return false;
    }
    uint16_t vendor = 0, cmd = 0;
    if (!cfg_rd16(fd, 0x00, &vendor) || !cfg_rd16(fd, PCI_COMMAND_OFF, &cmd)) {
        perror("pread pci config");
        close(fd);
        return false;
    }
    if (vendor != 0x10EEu) {
        fprintf(stderr, "ERROR: %s vendor is 0x%04x (expected 0x10ee Xilinx)\n", bdf, vendor);
        close(fd);
        return false;
    }
    if ((cmd & PCI_CMD_MEMORY) == 0) {
        if (!cfg_wr16(fd, PCI_COMMAND_OFF, (uint16_t)(cmd | PCI_CMD_MEMORY))) {
            perror("pwrite PCI_COMMAND_MEMORY");
            close(fd);
            return false;
        }
    }
    close(fd);
    return true;
}

static bool check_endpoint_link(const char *bdf, unsigned int *speed_out, unsigned int *width_out) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "/sys/bus/pci/devices/%s/config", bdf);
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    int exp = find_pci_cap(fd, PCI_CAP_ID_EXP);
    uint16_t lnksta = 0;
    bool ok = (exp >= 0) && cfg_rd16(fd, exp + 0x12, &lnksta);
    close(fd);
    if (!ok) return false;
    *speed_out = (unsigned int)(lnksta & 0xFu);
    *width_out = (unsigned int)((lnksta >> 4) & 0x3Fu);
    return true;
}

static bool resolve_parent_root_port(const char *bdf, char parent_out[64]) {
    char link_path[PATH_MAX], resolved[PATH_MAX];
    snprintf(link_path, sizeof(link_path), "/sys/bus/pci/devices/%s", bdf);
    if (!realpath(link_path, resolved)) {
        perror(link_path);
        return false;
    }
    char *dir = dirname(resolved);
    char *base = basename(dir);
    if (!base || strlen(base) < 7 || strchr(base, ':') == NULL) {
        fprintf(stderr, "ERROR: Could not parse parent PCI bridge BDF from %s\n", dir);
        return false;
    }
    snprintf(parent_out, 64, "%s", base);
    return true;
}

static bool write_sysfs_str(const char *path, const char *val) {
    int fd = open(path, O_WRONLY);
    if (fd < 0) {
        perror(path);
        return false;
    }
    size_t len = strlen(val);
    ssize_t n = write(fd, val, len);
    int saved = errno;
    close(fd);
    if (n < (ssize_t)len) {
        errno = saved;
        perror(path);
        return false;
    }
    return true;
}

static bool write_sysfs_one(const char *path) {
    return write_sysfs_str(path, "1\n");
}

static bool read_sysfs_token(const char *path, char *out, size_t cap) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return false;
    ssize_t n = read(fd, out, cap - 1);
    close(fd);
    if (n <= 0) return false;
    out[n] = '\0';
    while (n > 0 && (out[n - 1] == '\n' || out[n - 1] == '\r' || out[n - 1] == ' ')) {
        out[--n] = '\0';
    }
    return n > 0;
}

static int cmd_status(const char *bar0_path) {
    int fd = open(bar0_path, O_RDONLY | O_SYNC);
    if (fd < 0) {
        perror(bar0_path);
        return 1;
    }
    volatile uint8_t *bar0 = mmap(NULL, BAR0_MAP_BYTES, PROT_READ, MAP_SHARED, fd, 0);
    if (bar0 == MAP_FAILED) {
        perror("mmap BAR0");
        close(fd);
        return 1;
    }
    card_snap_t snap;
    read_card_snapshot(bar0, &snap);
    munmap((void *)bar0, BAR0_MAP_BYTES);
    close(fd);

    print_card_snapshot("ICAP_CARD_STATUS", &snap);
    if (snap.qsfp_id != QSFP_CORE_ID_MAGIC) {
        fprintf(stderr, "ERROR: QSFP/ICAP block not present at BAR0+0x5000 (got 0x%08x)\n", snap.qsfp_id);
        return 1;
    }
    if ((snap.icap_status & 0x9u) != 0x9u) {
        fprintf(stderr, "ERROR: ICAPE3 block not initialized (icap_status=0x%08x)\n", snap.icap_status);
        return 1;
    }
    return 0;
}

static int cmd_trigger(const char *bdf, uint32_t wbstar, uint32_t delay_ms) {
    if (delay_ms < 50u || delay_ms > 10000u) {
        fprintf(stderr, "ERROR: --delay-ms must be in 50..10000 ms (got %u)\n", delay_ms);
        return 2;
    }

    char drv_link[PATH_MAX], res0_path[PATH_MAX], remove_path[PATH_MAX], parent_bdf[64];
    snprintf(drv_link, sizeof(drv_link), "/sys/bus/pci/devices/%s/driver", bdf);
    if (access(drv_link, F_OK) == 0) {
        fprintf(stderr, "ERROR: A kernel driver is still bound to %s (%s exists); unload xdma first.\n",
                bdf, drv_link);
        return 1;
    }

    if (!resolve_parent_root_port(bdf, parent_bdf)) return 1;
    if (!ensure_pci_memory_space(bdf)) return 1;

    unsigned int pre_speed = 0, pre_width = 0;
    if (!check_endpoint_link(bdf, &pre_speed, &pre_width)) {
        fprintf(stderr, "ERROR: Could not read PCIe LnkSta on %s\n", bdf);
        return 1;
    }
    printf("TARGET_ENDPOINT: bdf=%s parent_root_port=%s pre_link=Gen%u_x%u\n",
           bdf, parent_bdf, pre_speed, pre_width);

    snprintf(res0_path, sizeof(res0_path), "/sys/bus/pci/devices/%s/resource0", bdf);
    int res0_fd = open(res0_path, O_RDWR | O_SYNC);
    if (res0_fd < 0) {
        perror(res0_path);
        return 1;
    }
    volatile uint8_t *bar0 = mmap(NULL, BAR0_MAP_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, res0_fd, 0);
    if (bar0 == MAP_FAILED) {
        perror("mmap resource0");
        close(res0_fd);
        return 1;
    }

    card_snap_t pre_snap;
    read_card_snapshot(bar0, &pre_snap);
    print_card_snapshot("PRE_RELOAD", &pre_snap);

    if (pre_snap.qsfp_id != QSFP_CORE_ID_MAGIC || (pre_snap.icap_status & 0x9u) != 0x9u) {
        fprintf(stderr, "ERROR: Running FPGA image does not expose active ICAPE3 hot-reload (qsfp=0x%08x icap_status=0x%08x)\n",
                pre_snap.qsfp_id, pre_snap.icap_status);
        munmap((void *)bar0, BAR0_MAP_BYTES);
        close(res0_fd);
        return 1;
    }

    if (!preflight_verify_flash_sync(bar0, wbstar)) {
        munmap((void *)bar0, BAR0_MAP_BYTES);
        close(res0_fd);
        return 1;
    }

    // Pin parent root port runtime PM (`power/control = "on"`) before removing the child
    // endpoint; otherwise Linux `pcieport` runtime-suspends the empty root port (~100 ms
    // autosuspend into D3hot/D3cold), gating PCIe slot refclk/link training across IPROG.
    char parent_pm_path[PATH_MAX];
    char saved_pm_ctrl[32] = {0};
    bool pm_pinned = false;
    snprintf(parent_pm_path, sizeof(parent_pm_path), "/sys/bus/pci/devices/%s/power/control", parent_bdf);
    if (read_sysfs_token(parent_pm_path, saved_pm_ctrl, sizeof(saved_pm_ctrl)) &&
        strcmp(saved_pm_ctrl, "on") != 0) {
        if (write_sysfs_str(parent_pm_path, "on\n")) {
            pm_pinned = true;
            printf("ROOT_PORT_PM_PINNED: port=%s power/control=%s->on\n", parent_bdf, saved_pm_ctrl);
        }
    }

    // Open parent root port config space to mask transient link-down AER bits cleanly.
    char parent_cfg_path[PATH_MAX];
    snprintf(parent_cfg_path, sizeof(parent_cfg_path), "/sys/bus/pci/devices/%s/config", parent_bdf);
    int pcfg_fd = open(parent_cfg_path, O_RDWR);
    if (pcfg_fd < 0) {
        perror(parent_cfg_path);
        if (pm_pinned) {
            char restore_buf[40];
            snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
            write_sysfs_str(parent_pm_path, restore_buf);
        }
        munmap((void *)bar0, BAR0_MAP_BYTES);
        close(res0_fd);
        return 1;
    }

    int p_exp_off = find_pci_cap(pcfg_fd, PCI_CAP_ID_EXP);
    int p_aer_off = find_pcie_ext_cap(pcfg_fd, PCI_EXT_CAP_ID_AER);
    uint32_t saved_uemsk = 0, saved_cemsk = 0;
    bool aer_masked = false;

    if (p_aer_off >= 0) {
        if (!cfg_rd32(pcfg_fd, p_aer_off + AER_UEMSK_OFF, &saved_uemsk) ||
            !cfg_rd32(pcfg_fd, p_aer_off + AER_CEMSK_OFF, &saved_cemsk)) {
            fprintf(stderr, "ERROR: Failed reading AER masks on root port %s\n", parent_bdf);
            close(pcfg_fd);
            if (pm_pinned) {
                char restore_buf[40];
                snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
                write_sysfs_str(parent_pm_path, restore_buf);
            }
            munmap((void *)bar0, BAR0_MAP_BYTES);
            close(res0_fd);
            return 1;
        }
        uint32_t tmp_uemsk = saved_uemsk | AER_UE_DLP | AER_UE_SDES;
        uint32_t tmp_cemsk = saved_cemsk | AER_CE_RXERR | AER_CE_REPLAY_TO;
        if (!cfg_wr32(pcfg_fd, p_aer_off + AER_UEMSK_OFF, tmp_uemsk) ||
            !cfg_wr32(pcfg_fd, p_aer_off + AER_CEMSK_OFF, tmp_cemsk)) {
            fprintf(stderr, "ERROR: Failed masking AER on root port %s\n", parent_bdf);
            close(pcfg_fd);
            if (pm_pinned) {
                char restore_buf[40];
                snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
                write_sysfs_str(parent_pm_path, restore_buf);
            }
            munmap((void *)bar0, BAR0_MAP_BYTES);
            close(res0_fd);
            return 1;
        }
        aer_masked = true;
        printf("ROOT_PORT_AER_MASKED: port=%s aer_off=0x%x uemsk=0x%08x->0x%08x cemsk=0x%08x->0x%08x\n",
               parent_bdf, p_aer_off, saved_uemsk, tmp_uemsk, saved_cemsk, tmp_cemsk);
    }

    snprintf(remove_path, sizeof(remove_path), "/sys/bus/pci/devices/%s/remove", bdf);
    int remove_fd = open(remove_path, O_WRONLY);
    if (remove_fd < 0) {
        perror(remove_path);
        if (aer_masked) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_UEMSK_OFF, saved_uemsk);
            cfg_wr32(pcfg_fd, p_aer_off + AER_CEMSK_OFF, saved_cemsk);
        }
        close(pcfg_fd);
        if (pm_pinned) {
            char restore_buf[40];
            snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
            write_sysfs_str(parent_pm_path, restore_buf);
        }
        munmap((void *)bar0, BAR0_MAP_BYTES);
        close(res0_fd);
        return 1;
    }

    fflush(stdout);

    // --- Critical Section: arm 78.125 MHz countdown, immediately unmap BAR0 & remove PCI device ---
    double t_arm = now_sec();
    wr32(bar0, QSFP_ICAP_WBSTAR_OFF, wbstar);
    wr32(bar0, QSFP_ICAP_UNLOCK_OFF, ICAP_UNLOCK_MAGIC);
    wr32(bar0, QSFP_ICAP_CTRL_OFF,   (ICAP_GO_HI16 << 16) | (delay_ms & 0x7FFFu));
    uint32_t armed_st = rd32(bar0, QSFP_ICAP_STATUS_OFF);

    if ((armed_st & (1u << 5)) == 0) {
        wr32(bar0, QSFP_ICAP_CTRL_OFF, 0u);
        close(remove_fd);
        if (aer_masked) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_UEMSK_OFF, saved_uemsk);
            cfg_wr32(pcfg_fd, p_aer_off + AER_CEMSK_OFF, saved_cemsk);
        }
        close(pcfg_fd);
        if (pm_pinned) {
            char restore_buf[40];
            snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
            write_sysfs_str(parent_pm_path, restore_buf);
        }
        munmap((void *)bar0, BAR0_MAP_BYTES);
        close(res0_fd);
        fprintf(stderr, "ERROR: ICAPE3 countdown failed to arm (icap_status=0x%08x)\n", armed_st);
        return 1;
    }

    munmap((void *)bar0, BAR0_MAP_BYTES);
    bar0 = NULL;
    close(res0_fd);
    res0_fd = -1;

    ssize_t rn = write(remove_fd, "1\n", 2);
    int rem_err = errno;
    close(remove_fd);
    double dt_remove_ms = (now_sec() - t_arm) * 1e3;

    if (rn < 1) {
        errno = rem_err;
        perror("write sysfs remove");
    }
    printf("ICAP_ARMED_AND_PCI_REMOVED: delay_ms=%u remove_done_in=%.2fms (margin=%.2fms)\n",
           delay_ms, dt_remove_ms, (double)delay_ms - dt_remove_ms);
    fflush(stdout);

    // Wait for countdown + 51 MHz SPIx4 bitstream reload (~500 ms) + MIG DDR4 calibration (~200 ms)
    sleep_ms(delay_ms + 950u);

    // Clear sticky RW1C link-drop status bits BEFORE restoring original AER masks
    if (p_aer_off >= 0) {
        uint32_t uesta = 0, cesta = 0;
        if (cfg_rd32(pcfg_fd, p_aer_off + AER_UESTA_OFF, &uesta) && uesta != 0) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_UESTA_OFF, uesta);
        }
        if (cfg_rd32(pcfg_fd, p_aer_off + AER_CESTA_OFF, &cesta) && cesta != 0) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_CESTA_OFF, cesta);
        }
    }
    if (p_exp_off >= 0) {
        uint16_t devsta = 0;
        if (cfg_rd16(pcfg_fd, p_exp_off + 0x0A, &devsta) && (devsta & 0x000Fu) != 0) {
            cfg_wr16(pcfg_fd, p_exp_off + 0x0A, (uint16_t)(devsta & 0x000Fu));
        }
    }

    // Rescan PCIe bus and poll up to 10.0 s until endpoint resource0 re-enumerates
    bool found = false;
    double rescan_dl = now_sec() + 10.0;
    while (now_sec() < rescan_dl) {
        if (!write_sysfs_one("/sys/bus/pci/rescan")) break;
        if (access(res0_path, F_OK) == 0) {
            found = true;
            break;
        }
        sleep_ms(250u);
    }

    // Always clear any trailing RW1C bits from link retraining and restore original AER masks
    if (p_aer_off >= 0) {
        uint32_t uesta = 0, cesta = 0;
        if (cfg_rd32(pcfg_fd, p_aer_off + AER_UESTA_OFF, &uesta) && uesta != 0) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_UESTA_OFF, uesta);
        }
        if (cfg_rd32(pcfg_fd, p_aer_off + AER_CESTA_OFF, &cesta) && cesta != 0) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_CESTA_OFF, cesta);
        }
        if (aer_masked) {
            cfg_wr32(pcfg_fd, p_aer_off + AER_UEMSK_OFF, saved_uemsk);
            cfg_wr32(pcfg_fd, p_aer_off + AER_CEMSK_OFF, saved_cemsk);
        }
    }
    close(pcfg_fd);

    if (!found) {
        if (pm_pinned) {
            char restore_buf[40];
            snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
            write_sysfs_str(parent_pm_path, restore_buf);
        }
        fprintf(stderr, "ERROR: %s did not re-enumerate within 10s after ICAPE3 IPROG!\n", bdf);
        return 1;
    }

    if (pm_pinned) {
        char restore_buf[40];
        snprintf(restore_buf, sizeof(restore_buf), "%s\n", saved_pm_ctrl);
        write_sysfs_str(parent_pm_path, restore_buf);
    }

    double dt_total_s = now_sec() - t_arm;
    if (!ensure_pci_memory_space(bdf)) return 1;

    unsigned int post_speed = 0, post_width = 0;
    if (!check_endpoint_link(bdf, &post_speed, &post_width)) {
        fprintf(stderr, "ERROR: Failed reading post-reload LnkSta on %s\n", bdf);
        return 1;
    }

    res0_fd = open(res0_path, O_RDONLY | O_SYNC);
    if (res0_fd < 0) {
        perror(res0_path);
        return 1;
    }
    bar0 = mmap(NULL, BAR0_MAP_BYTES, PROT_READ, MAP_SHARED, res0_fd, 0);
    if (bar0 == MAP_FAILED) {
        perror("mmap post-reload resource0");
        close(res0_fd);
        return 1;
    }

    // Wait up to 2.0 s for DDR4 MIG calibration + startup BOOTSTS readback
    card_snap_t post_snap;
    double cal_dl = now_sec() + 2.0;
    do {
        read_card_snapshot(bar0, &post_snap);
        if (post_snap.mig_stat == 0xA501u && (post_snap.icap_status & 0x9u) == 0x9u) break;
        sleep_ms(20u);
    } while (now_sec() < cal_dl);

    munmap((void *)bar0, BAR0_MAP_BYTES);
    close(res0_fd);

    print_card_snapshot("POST_RELOAD", &post_snap);
    printf("HOT_RELOAD_SUMMARY: bdf=%s link=Gen%u_x%u->Gen%u_x%u usr_access=0x%08x->0x%08x "
           "internal_prog_0=%u->%u elapsed=%.3fs\n",
           bdf, pre_speed, pre_width, post_speed, post_width,
           pre_snap.usr_access, post_snap.usr_access,
           (pre_snap.bootsts >> 2) & 1u, (post_snap.bootsts >> 2) & 1u,
           dt_total_s);

    if (post_speed < pre_speed || post_width < pre_width) {
        fprintf(stderr, "ERROR: PCIe link degraded after reload (Gen%u x%u -> Gen%u x%u)\n",
                pre_speed, pre_width, post_speed, post_width);
        return 1;
    }
    if (post_snap.fwe_id != FWE_CORE_ID_MAGIC || post_snap.qsfp_id != QSFP_CORE_ID_MAGIC) {
        fprintf(stderr, "ERROR: Post-reload core IDs invalid (fwe=0x%08x qsfp=0x%08x)\n",
                post_snap.fwe_id, post_snap.qsfp_id);
        return 1;
    }
    if (post_snap.mig_stat != 0xA501u) {
        fprintf(stderr, "ERROR: Post-reload DDR4 MIG calibration failed (mig=0x%04x)\n",
                post_snap.mig_stat);
        return 1;
    }
    if (((post_snap.bootsts >> 2) & 1u) != 1u || (post_snap.bootsts & 1u) != 1u) {
        fprintf(stderr, "ERROR: Post-reload BOOTSTS did not record INTERNAL_PROG_0=1 (bootsts=0x%08x)\n",
                post_snap.bootsts);
        return 1;
    }
    if (((post_snap.bootsts >> 3) & 0xFu) != 0u) {
        fprintf(stderr, "ERROR: Post-reload BOOTSTS reports configuration error bits (bootsts=0x%08x)\n",
                post_snap.bootsts);
        return 1;
    }

    printf("ICAPE3_HOT_RELOAD_PASS\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 3 && strcmp(argv[1], "status") == 0) {
        return cmd_status(argv[2]);
    }
    if (argc >= 3 && strcmp(argv[1], "trigger") == 0) {
        const char *bdf   = argv[2];
        uint32_t wbstar   = 0x00000000u;
        uint32_t delay_ms = 350u;
        for (int i = 3; i < argc; i++) {
            if (strcmp(argv[i], "--wbstar") == 0 && i + 1 < argc) {
                wbstar = (uint32_t)strtoul(argv[++i], NULL, 0);
            } else if (strcmp(argv[i], "--delay-ms") == 0 && i + 1 < argc) {
                delay_ms = (uint32_t)strtoul(argv[++i], NULL, 0);
            } else {
                fprintf(stderr, "ERROR: Unknown argument: %s\n", argv[i]);
                return 2;
            }
        }
        return cmd_trigger(bdf, wbstar, delay_ms);
    }

    fprintf(stderr,
            "Usage:\n"
            "  %s status <bar0_dev_or_resource0>\n"
            "  %s trigger <0000:BB:DD.F> [--wbstar 0x00000000] [--delay-ms 350]\n",
            argv[0], argv[0]);
    return 2;
}
