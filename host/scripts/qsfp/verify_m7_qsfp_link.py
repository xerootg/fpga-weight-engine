#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Live M7 two-card 100G QSFP28 optical DOM (open-drain BAR0 bit-bang), TX/RX polarity, and link benchmark verifier."""

from __future__ import annotations

import argparse
import json
import math
import mmap
import os
import re
import struct
import sys
import time
from typing import Any

BAR0_QSFP_BASE = 0x5000
BAR0_DNA_BASE = 0x3000
BAR0_FWE_BASE = 0x6000
UI_CLK_HZ = 333_250_000.0  # 100 MHz * (40 / 3) / 4 = 333.25 MHz exact MIG ui_clk


def uw_from_raw(raw_u16: int) -> float:
    return raw_u16 * 0.1


def dbm_from_raw(raw_u16: int) -> float:
    uw = uw_from_raw(raw_u16)
    if uw <= 0.0:
        return -40.0
    return 10.0 * math.log10(uw / 1000.0)


def decode_dom_raw(b2_b5: int, temp_vcc: int, rx_raw: list[int],
                   tb_raw: list[int] | None = None, tp_raw: list[int] | None = None) -> dict[str, Any]:
    b2 = (b2_b5 >> 24) & 0xFF
    b3 = (b2_b5 >> 16) & 0xFF
    b4 = (b2_b5 >> 8) & 0xFF
    b5 = b2_b5 & 0xFF

    temp_s16 = (temp_vcc >> 16) & 0xFFFF
    if temp_s16 >= 0x8000:
        temp_s16 -= 0x10000
    temp_c = temp_s16 / 256.0
    vcc_v = (temp_vcc & 0xFFFF) * 0.0001

    out: dict[str, Any] = {
        "b2_b5_hex": f"0x{b2_b5:08X}",
        "byte2": f"0x{b2:02X}",
        "byte3_los": f"0x{b3:02X}",
        "tx_los_mask": (b3 >> 4) & 0xF,
        "rx_los_mask": b3 & 0xF,
        "byte4_tx_fault": f"0x{b4:02X}",
        "tx_fault_mask": b4 & 0xF,
        "byte5_lol": f"0x{b5:02X}",
        "tx_lol_mask": (b5 >> 4) & 0xF,
        "rx_lol_mask": b5 & 0xF,
        "temp_c": round(temp_c, 2),
        "vcc_v": round(vcc_v, 4),
        "rx_uw": [round(uw_from_raw(r), 1) for r in rx_raw],
        "rx_dbm": [round(dbm_from_raw(r), 2) for r in rx_raw],
    }
    if tb_raw is not None:
        out["tx_bias_ma"] = [round(r * 0.002, 2) for r in tb_raw]
    if tp_raw is not None:
        out["tx_uw"] = [round(uw_from_raw(r), 1) for r in tp_raw]
        out["tx_dbm"] = [round(dbm_from_raw(r), 2) for r in tp_raw]
    return out


def parse_card2_vio_log(path: str | None) -> dict[str, Any] | None:
    if not path or not os.path.isfile(path):
        return None
    txt = open(path, "r", encoding="utf-8", errors="replace").read()
    vlines = [ln for ln in txt.splitlines() if "CARD2_LIVE_FIBER_STATUS:" in ln or "CARD2_OPTICAL_DEFAULT:" in ln]
    dlines = [ln for ln in txt.splitlines() if "CARD2_SFF_DOM:" in ln]
    idlines = [ln for ln in txt.splitlines() if "CARD2_SFF_ID:" in ln]
    nacklines = [ln for ln in txt.splitlines() if "CARD2_SFF_NACK:" in ln]
    out: dict[str, Any] = {}
    if vlines:
        last = vlines[-1]
        vals = {int(m.group(1)): int(m.group(2), 16) for m in re.finditer(r"in(\d+)=0x([0-9A-Fa-f]+)", last)}
        if len(vals) >= 10:
            lstat = vals[0]
            mig_map = vals[1]
            out.update({
                "raw_line": last,
                "link_status_hex": f"0x{lstat:08X}",
                "qpll0lock": lstat & 1,
                "tx_reset_done": (lstat >> 1) & 1,
                "rx_reset_done": (lstat >> 2) & 1,
                "block_lock": (lstat >> 12) & 0xF,
                "lane_up": (lstat >> 16) & 0xF,
                "channel_up": (lstat >> 20) & 1,
                "remote_channel_up": (lstat >> 21) & 1,
                "remote_lane_up": (lstat >> 22) & 0xF,
                "mig_status_hex": f"0x{(mig_map >> 16) & 0xFFFF:04X}",
                "deskew_spread": (mig_map >> 12) & 0xF,
                "auto_polarity_hex": f"0x{(mig_map >> 8) & 0xF:X}",
                "phys_lane_ids": [(mig_map >> (2 * i)) & 3 for i in range(4)],
                "err_cnts_hex": f"0x{vals[2]:08X}",
                "rx_ok_cnt": vals[9],
            })
    if dlines:
        dm = re.search(
            r"b2_b5=0x([0-9A-Fa-f]+)\s+temp_vcc=0x([0-9A-Fa-f]+)\s+rx_raw=\((\d+),(\d+),(\d+),(\d+)\)\s+"
            r"txb_raw=\((\d+),(\d+),(\d+),(\d+)\)\s+txp_raw=\((\d+),(\d+),(\d+),(\d+)\)",
            dlines[-1],
        )
        if dm:
            g = dm.groups()
            out["dom"] = decode_dom_raw(
                b2_b5=int(g[0], 16),
                temp_vcc=int(g[1], 16),
                rx_raw=[int(g[2]), int(g[3]), int(g[4]), int(g[5])],
                tb_raw=[int(g[6]), int(g[7]), int(g[8]), int(g[9])],
                tp_raw=[int(g[10]), int(g[11]), int(g[12]), int(g[13])],
            )
            out["dom"]["i2c_ack"] = True
    elif nacklines:
        out["dom"] = {"i2c_ack": False, "raw_nack": nacklines[-1]}
    if idlines:
        idm = re.search(r"vendor=\{(.*?)\}\s+pn=\{(.*?)\}\s+sn=\{(.*?)\}", idlines[-1])
        if idm:
            out["transceiver"] = {"vendor": idm.group(1), "pn": idm.group(2), "sn": idm.group(3)}
    return out or None


class Bar0Qsfp:
    def __init__(self, dev_path: str) -> None:
        self.fd = os.open(dev_path, os.O_RDWR | os.O_SYNC)
        self.mm = mmap.mmap(self.fd, 32768, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=0)

    def close(self) -> None:
        self.mm.close()
        os.close(self.fd)

    def rd32(self, off: int) -> int:
        return struct.unpack_from("<I", self.mm, off)[0]

    def wr32(self, off: int, val: int) -> None:
        struct.pack_into("<I", self.mm, off, val & 0xFFFFFFFF)

    def qrd(self, qoff: int) -> int:
        return self.rd32(BAR0_QSFP_BASE + qoff)

    def qwr(self, qoff: int, val: int) -> None:
        self.wr32(BAR0_QSFP_BASE + qoff, val)

    # --- Open-drain BAR0 + 0x5034 / 0x5038 SFF-8636 I2C bit-bang (~2 kHz, clock-stretch safe) ---
    def _bb_drive(self, scl: int, sda: int) -> None:
        # Keep MOD_SEL_L=0 (bit 0=1), RESET_L=1 (bit 1=0), LP_MODE=0 (bit 2=1)
        v = 0x05
        if not scl:
            v |= 1 << 4
        if not sda:
            v |= 1 << 5
        self.qwr(0x034, v)
        _ = self.qrd(0x038)  # flush PCIe posted write
        time.sleep(0.00025)
        if scl:
            # Respect SFF-8636 slave clock stretching on SCL release
            for _ in range(200):
                if ((self.qrd(0x038) >> 5) & 1) == 1:
                    break
                time.sleep(0.0001)

    def reset_qsfp_i2c_if_needed(self) -> None:
        self.qwr(0x034, 0x05)
        time.sleep(0.002)
        g_idle = self.qrd(0x038)
        self.qwr(0x034, 0x15)
        time.sleep(0.002)
        g_scl0 = self.qrd(0x038)
        self.qwr(0x034, 0x05)
        time.sleep(0.002)
        if (((g_idle >> 6) & 1) == 0) or (((g_scl0 >> 6) & 1) == 0):
            # Pulse RESET_L low for 50 ms to reset wedged SFF-8636 I2C slave, then wait 2.2 s for laser warmup
            self.qwr(0x034, 0x07)
            time.sleep(0.05)
            self.qwr(0x034, 0x05)
            time.sleep(2.2)

    def _bb_sda_in(self) -> int:
        return (self.qrd(0x038) >> 6) & 1

    def _bb_start(self) -> None:
        self._bb_drive(1, 1)
        self._bb_drive(1, 0)
        self._bb_drive(0, 0)

    def _bb_stop(self) -> None:
        self._bb_drive(0, 0)
        self._bb_drive(1, 0)
        self._bb_drive(1, 1)

    def _bb_tx_byte(self, b: int) -> bool:
        for i in range(7, -1, -1):
            bit = (b >> i) & 1
            self._bb_drive(0, bit)
            self._bb_drive(1, bit)
            self._bb_drive(0, bit)
        self._bb_drive(0, 1)
        self._bb_drive(1, 1)
        ack = self._bb_sda_in() == 0
        self._bb_drive(0, 1)
        return ack

    def _bb_rx_byte(self, send_ack: bool) -> int:
        val = 0
        self._bb_drive(0, 1)
        for _ in range(8):
            self._bb_drive(1, 1)
            val = (val << 1) | self._bb_sda_in()
            self._bb_drive(0, 1)
        ack_sda = 0 if send_ack else 1
        self._bb_drive(0, ack_sda)
        self._bb_drive(1, ack_sda)
        self._bb_drive(0, 1)
        return val

    def sff_read_range(self, start_reg: int, count: int) -> bytes:
        self._bb_start()
        if not self._bb_tx_byte(0xA0):
            self._bb_stop()
            raise RuntimeError("Card #1 SFF-8636 NACK on 0xA0")
        if not self._bb_tx_byte(start_reg & 0xFF):
            self._bb_stop()
            raise RuntimeError(f"Card #1 SFF-8636 NACK on reg 0x{start_reg:02X}")
        self._bb_start()
        if not self._bb_tx_byte(0xA1):
            self._bb_stop()
            raise RuntimeError("Card #1 SFF-8636 NACK on 0xA1")
        out = bytearray()
        for i in range(count):
            out.append(self._bb_rx_byte(i + 1 < count))
        self._bb_stop()
        return bytes(out)

    def read_card1_dom(self) -> dict[str, Any]:
        b2_5 = self.sff_read_range(2, 4)
        b22_6 = self.sff_read_range(22, 6)
        b34_24 = self.sff_read_range(34, 24)
        w_b2_5 = struct.unpack(">I", b2_5)[0]
        w_tv = (b22_6[0] << 24) | (b22_6[1] << 16) | (b22_6[4] << 8) | b22_6[5]
        u16s = list(struct.unpack(">12H", b34_24))
        return decode_dom_raw(w_b2_5, w_tv, u16s[0:4], u16s[4:8], u16s[8:12])

    def run_hw_bench(self, mode: int, beats: int, total_pkts: int, timeout_s: float = 15.0) -> dict[str, Any]:
        ctrl = self.qrd(0x004)
        self.qwr(0x004, ctrl | (1 << 6))
        time.sleep(0.001)
        self.qwr(0x004, ctrl & ~(1 << 6))

        self.qwr(0x024, total_pkts)
        self.qwr(0x020, (1 << 31) | ((mode & 0xFF) << 16) | (beats & 0xFFFF))

        t0 = time.monotonic()
        while time.monotonic() - t0 < timeout_s:
            bstat = self.qrd(0x028)
            busy = bstat & 1
            done = (bstat >> 1) & 1
            if not busy and done:
                cyc = self.qrd(0x02C)
                pongs = self.qrd(0x030)
                errs = self.qrd(0x014)
                tx_pkts = self.qrd(0x018)
                rx_ok = self.qrd(0x01C)
                last_rtt_cyc = (bstat >> 16) & 0xFFFF
                pay_errs = (bstat >> 2) & 0x3FFF
                payload_bytes_per_pkt = beats * 32
                wire_bytes_per_pkt = (beats + 2) * 32
                elapsed_s = cyc / UI_CLK_HZ
                payload_total_bytes = total_pkts * payload_bytes_per_pkt
                bidir_payload_bytes = (2 if mode == 0x01 else 1) * payload_total_bytes
                return {
                    "mode": "PING_PONG" if mode == 0x01 else "STREAM",
                    "beats": beats,
                    "payload_bytes_per_pkt": payload_bytes_per_pkt,
                    "wire_bytes_per_pkt": wire_bytes_per_pkt,
                    "total_pkts": total_pkts,
                    "elapsed_ui_cycles": cyc,
                    "elapsed_ms": round(elapsed_s * 1e3, 4),
                    "last_rtt_ui_cycles": last_rtt_cyc,
                    "last_rtt_ns": round(last_rtt_cyc * (1e9 / UI_CLK_HZ), 2),
                    "one_way_ns": round(0.5 * last_rtt_cyc * (1e9 / UI_CLK_HZ), 2),
                    "unidir_payload_gbps": round((payload_total_bytes * 8.0) / (elapsed_s * 1e9), 3) if elapsed_s > 0 else 0.0,
                    "unidir_payload_GB_s": round(payload_total_bytes / (elapsed_s * 1e9), 3) if elapsed_s > 0 else 0.0,
                    "unidir_framed_gbps": round((total_pkts * wire_bytes_per_pkt * 8.0) / (elapsed_s * 1e9), 3) if elapsed_s > 0 else 0.0,
                    "bidir_payload_GB_s": round(bidir_payload_bytes / (elapsed_s * 1e9), 3) if elapsed_s > 0 else 0.0,
                    "pongs_rcvd": pongs,
                    "tx_pkt_cnt": tx_pkts,
                    "rx_pkt_ok_cnt": rx_ok,
                    "err_cnts_hex": f"0x{errs:08X}",
                    "crc_errs": errs & 0xFFFF,
                    "soft_errs": (errs >> 16) & 0xFF,
                    "hard_errs": (errs >> 24) & 0xFF,
                    "payload_errs": pay_errs,
                }
            time.sleep(0.002)
        raise TimeoutError(f"Hardware bench timed out (mode=0x{mode:02X} beats={beats} pkts={total_pkts})")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dev", default="/dev/xdma0_user")
    ap.add_argument("--card2-vio-log", default="")
    ap.add_argument("--out-json", default="")
    ap.add_argument("--skip-qsfp-reset", action="store_true")
    args = ap.parse_args()

    q = Bar0Qsfp(args.dev)
    try:
        fwe_id = q.rd32(BAR0_FWE_BASE + 0x000)
        fwe_p2 = q.rd32(BAR0_FWE_BASE + 0x03C)
        d0, d1, d2 = q.rd32(BAR0_DNA_BASE + 0), q.rd32(BAR0_DNA_BASE + 4), q.rd32(BAR0_DNA_BASE + 8)
        card1_dna = f"{d2:08X}{d1:08X}{d0:08X}"

        core_id = q.qrd(0x000)
        if core_id != 0x51534650:
            raise RuntimeError(f"Expected QSFP CORE_ID 0x51534650 at BAR0+0x5000, got 0x{core_id:08X}")

        # Ensure default optical fiber mode with auto-polarity frozen at 0x0 (bit 17=1, LP_MODE=0, MOD_SEL_L=0)
        # and reset GTY BEFORE any RESET_L pulse so SPTSBP2CLCKS boots onto a steady 4x25.78125G TX clock.
        q.qwr(0x004, 0x0002000D)
        time.sleep(0.05)
        q.qwr(0x004, 0x00020005)
        time.sleep(0.2)
        if not args.skip_qsfp_reset:
            q.reset_qsfp_i2c_if_needed()

        c1_i2c_ok = True
        c1_i2c_err = ""
        c1_vendor, c1_pn, c1_sn = "", "", ""
        try:
            c1_dom = q.read_card1_dom()
        except RuntimeError as first_exc:
            if not args.skip_qsfp_reset:
                # Hot-swapped module may need an explicit SFF-8679 RESET_L pulse + 3.0 s initialization
                q.qwr(0x004, 0x00020007)
                time.sleep(0.06)
                q.qwr(0x004, 0x00020005)
                time.sleep(3.0)
            try:
                if args.skip_qsfp_reset:
                    raise first_exc
                c1_dom = q.read_card1_dom()
            except RuntimeError as exc:
                c1_i2c_ok = False
                c1_i2c_err = str(exc)
                c1_dom = {
                    "i2c_ack": False,
                    "i2c_error": c1_i2c_err,
                    "rx_uw": [0.0, 0.0, 0.0, 0.0],
                    "rx_dbm": [-40.0, -40.0, -40.0, -40.0],
                    "tx_uw": [0.0, 0.0, 0.0, 0.0],
                    "tx_dbm": [-40.0, -40.0, -40.0, -40.0],
                    "byte3_los": "NACK",
                    "tx_los_mask": 0xF,
                    "rx_los_mask": 0xF,
                    "byte5_lol": "NACK",
                    "tx_lol_mask": 0xF,
                    "rx_lol_mask": 0xF,
                    "temp_c": 0.0,
                    "vcc_v": 0.0,
                }

        c1_rx_lit = c1_i2c_ok and all(v > 100.0 for v in c1_dom["rx_uw"])
        lstat_pre = q.qrd(0x008)
        if (((lstat_pre >> 20) & 1) == 0) and (c1_rx_lit or not c1_i2c_ok):
            q.qwr(0x004, 0x0000000D)
            time.sleep(0.05)
            q.qwr(0x004, 0x00000005)
            time.sleep(0.5)

        # Clear transient lock counters once after optical link stabilizes
        q.qwr(0x004, 0x00000045)
        time.sleep(0.005)
        q.qwr(0x004, 0x00000005)
        time.sleep(0.1)

        lstat = q.qrd(0x008)
        mig_loc = q.qrd(0x00C)
        lmap = q.qrd(0x010)
        errs = q.qrd(0x014)
        gpio_in_raw = q.qrd(0x038)

        if c1_i2c_ok:
            c1_dom = q.read_card1_dom()
            c1_dom["i2c_ack"] = True
            c1_vendor = q.sff_read_range(148, 16).decode("ascii", errors="replace").strip()
            c1_pn = q.sff_read_range(168, 16).decode("ascii", errors="replace").strip()
            c1_sn = q.sff_read_range(196, 16).decode("ascii", errors="replace").strip()

        channel_up = (lstat >> 20) & 1
        lane_up = (lstat >> 16) & 0xF
        rem_channel_up = (lstat >> 21) & 1
        rem_lane_up = (lstat >> 22) & 0xF

        c2_vio = parse_card2_vio_log(args.card2_vio_log)

        c1_tx_lit = c1_i2c_ok and all(v > 500.0 for v in c1_dom.get("tx_uw", [0.0]))
        c1_rx_lit = c1_i2c_ok and all(v > 100.0 for v in c1_dom["rx_uw"])
        c1_rx_dark = c1_i2c_ok and all(v < 10.0 for v in c1_dom["rx_uw"])

        if channel_up == 1 and lane_up == 0xF and rem_channel_up == 1 and rem_lane_up == 0xF:
            verdict = "PASS_CROSSED_4X25G_LINK_UP"
        elif not c1_i2c_ok:
            verdict = "CARD1_QSFP_I2C_NACK_AND_NO_OPTICAL_RX_CHECK_SEATING_AND_LC_PAIR"
        elif c1_tx_lit and c1_rx_dark:
            verdict = "UNCROSSED_TX_TO_TX_SWAP_LC_PAIR"
        else:
            verdict = "PARTIAL_OR_CHECK_OPTICAL_DOM"

        benches: list[dict[str, Any]] = []
        if verdict == "PASS_CROSSED_4X25G_LINK_UP":
            benches.append(q.run_hw_bench(mode=0x01, beats=2, total_pkts=65536, timeout_s=10.0))
            benches.append(q.run_hw_bench(mode=0x01, beats=32, total_pkts=131072, timeout_s=10.0))
            benches.append(q.run_hw_bench(mode=0x03, beats=128, total_pkts=1048576, timeout_s=15.0))

        result: dict[str, Any] = {
            "verdict": verdict,
            "card1": {
                "fwe_id_hex": f"0x{fwe_id:08X}",
                "fwe_uram_kib": (fwe_p2 >> 16) & 0xFFFF,
                "fwe_k_max": fwe_p2 & 0xFF,
                "efuse_dna": card1_dna,
                "qsfp_core_id_hex": f"0x{core_id:08X}",
                "mig_status_hex": f"0x{mig_loc & 0xFFFF:04X}",
                "rem_rx_rdy": (mig_loc >> 16) & 1,
                "link_status_hex": f"0x{lstat:08X}",
                "qpll0lock": lstat & 1,
                "tx_reset_done": (lstat >> 1) & 1,
                "rx_reset_done": (lstat >> 2) & 1,
                "rx_cdr_stable": (lstat >> 3) & 1,
                "gtpowergood_hex": f"0x{(lstat >> 4) & 0xF:X}",
                "rxcdrlock_hex": f"0x{(lstat >> 8) & 0xF:X}",
                "block_lock_hex": f"0x{(lstat >> 12) & 0xF:X}",
                "lane_up_hex": f"0x{lane_up:X}",
                "channel_up": channel_up,
                "remote_channel_up": rem_channel_up,
                "remote_lane_up_hex": f"0x{rem_lane_up:X}",
                "gpio": {
                    "gpio_in_hex": f"0x{gpio_in_raw:02X}",
                    "mod_prsn_l": gpio_in_raw & 1,
                    "interrupt_l": (gpio_in_raw >> 1) & 1,
                    "lp_mode": (gpio_in_raw >> 2) & 1,
                    "reset_l": (gpio_in_raw >> 3) & 1,
                    "mod_sel_l": (gpio_in_raw >> 4) & 1,
                    "scl_in": (gpio_in_raw >> 5) & 1,
                    "sda_in": (gpio_in_raw >> 6) & 1,
                },
                "lane_map_hex": f"0x{lmap:08X}",
                "remote_mig_status_hex": f"0x{(lmap >> 16) & 0xFFFF:04X}",
                "deskew_spread_words": (lmap >> 12) & 0xF,
                "auto_polarity_hex": f"0x{(lmap >> 8) & 0xF:X}",
                "phys_to_logical_lanes": [(lmap >> (2 * i)) & 3 for i in range(4)],
                "err_cnts_hex": f"0x{errs:08X}",
                "transceiver": {"vendor": c1_vendor, "pn": c1_pn, "sn": c1_sn},
                "dom": c1_dom,
            },
            "card2_jtag_vio": c2_vio,
            "benchmarks": benches,
        }

        if args.out_json:
            with open(args.out_json, "w", encoding="utf-8") as fh:
                json.dump(result, fh, indent=2)
        print(json.dumps(result, indent=2))
        return 0
    finally:
        q.close()


if __name__ == "__main__":
    sys.exit(main())
