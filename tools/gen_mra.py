#!/usr/bin/env python3
"""Generate MRAs for the IremM75 core straight from MAME source. Engine: RodimusCoresMaster_MiSTer/tools/mra_lib.py
(its docstring has the release layout, the ioctl index map and the game-ID block).

Usage:
    gen_mra.py <releases_dir> [set ...]      (no sets: every supported set)
    gen_mra.py --check                       every GAME() in DRIVERS accounted for, every ROM_START parsed
    gen_mra.py --rom-budget                  block-RAM pages of the index-0 map vs max-game packing (passaudit 5c)

Index-0 layout (the dispatcher's Shared ROM blocks decode it by address only, never by variant):
    0x000000-0x037FFF  block RAM store (224 KB = the largest on-chip set, kikcubic), M75 / M77 / Duintronic / Bowmen:
        maincpu   region 0x00000-0x07FFF -> 0x000000   fixed 32 KB (main CPU 0x0000-0x7FFF)
        soundcpu                         -> 0x008000   64 KB
        maincpu   region 0x10000-0x2FFFF -> 0x018000   8 x 16 KB banks (main CPU 0x8000-0xBFFF)
        mcu                              -> 0x028000   4 KB (captainx M68705R3; captainx banks end at 0x027FFF)
      M80: maincpu 128 KB -> 0x000000 (banks 0-7 cover the whole region, bank 0-1 = fixed 0x0000-0x7FFF),
           soundcpu -> 0x020000
    Region bytes 0x8000-0xFFFF of maincpu are never read (banks start at region 0x10000): buccanrs / captainx load
    only the first 32 KB of their 64 KB u58 / 11.bin there (pre_place).
    0x040000-0x21FFFF  DDR3 only (ROM_OFFCHIP; ddr_rom mirrors the whole index-0 download):
        m72       0x040000  0x40000   sample ROM (64 KB M75 / M77 / Duintronic / Bowmen, 256 KB M80)
        chars     0x080000  0x20000   8x8 text layer
        sprites   0x0A0000  0x80000   16x16 sprites
        bgtiles   0x120000  0x100000  rear background (192 KB M75, 256 KB Duintronic, 1 MB Bowmen)
        tiles     0x080000  0x100000  M80 8x8 tiles (M80 has no chars / sprites region)
"""
import sys
sys.path.insert(0, "/Work/Projects/RodimusCoresMaster_MiSTer/tools")
import mra_lib

MAIN_SPLIT = [(0x00000, 0x08000, 0x000000), (0x10000, 0x20000, 0x018000)]   # (region offset, length, index-0 base)
M75_MACHINES = ("vigilant", "kikcubic", "buccanrs", "captainx", "bowmen")


class Core(mra_lib.Core):
    RBF = "IremM75"
    DRIVERS = ["vigilant.cpp", "m80.cpp"]
    MACRO_HEADERS = ["iremipt.h"]
    CLK_HZ, FRAME_HZ = 36_864_000, 6_144_000 / (384 * 284)     # rtl/pll set 0 (pll_switch); M75 frame
    ART_NATIVE = (256, 256)
    ART_NATIVE_BY = {"kikcubic": (384, 256), "shisen": (512, 256)}

    REGIONS = {
        "maincpu":  (0x000000, 0x30000),
        "soundcpu": (0x008000, 0x10000),
        "mcu":      (0x028000, 0x01000),
        "m72":      (0x040000, 0x40000),
        "chars":    (0x080000, 0x20000),
        "sprites":  (0x0A0000, 0x80000),
        "bgtiles":  (0x120000, 0x100000),
        "tiles":    (0x080000, 0x100000),
    }
    REGION_OVERRIDE = {**{m: {"maincpu": "split"} for m in M75_MACHINES},
                       "shisen": {"maincpu": (0, 0x000000, 0x20000), "soundcpu": (0, 0x020000, 0x10000)}}
    REGION_SPLIT = {m: {"maincpu": MAIN_SPLIT} for m in M75_MACHINES}
    IGNORED_REGIONS = {"plds", "proms"}
    ROM_PARALLEL = {}
    ROM_OFFCHIP = {
        "m72":     "sample ROM: the sound CPU reads one byte per IN 0x84 (ddr_rom byte port, Z80 WAIT)",
        "chars":   "text layer, pixel-rate fetch (ddr_rom row port)",
        "sprites": "sprites, line-buffer fetch during the previous line (ddr_rom row port)",
        "bgtiles": "rear background, 32-pixel rows at pixel rate (ddr_rom row port)",
        "tiles":   "M80 tile layer, pixel-rate fetch (ddr_rom row port)",
    }

    SUPPORTED = {
        ("vigilant", "empty_init"): 1,      # M75-A / M75-B
        ("kikcubic", "empty_init"): 2,      # M77-A-A
        ("buccanrs", "empty_init"): 3,      # Duintronic, 2 x YM2203
        ("captainx", "empty_init"): 4,      # Duintronic + M68705R3 decryption
        ("bowmen",   "init_bowmen"): 5,     # Ten-Level, 16-page background, bit-swapped main ROM
        ("shisen",   "empty_init"): 6,      # M80-A-A
    }
    SKIP = {
    }

    PORTS = [("IN0", "P1"), ("IN1", "P2"), ("IN2", "COIN"), ("DSW1",), ("DSW2",), ("UNUSED",)]

    # Last boot-time write to each hiscore.dat range (MAME write taps, 2026-12-10; the core matches MAME pixel-exact
    # on every set); START_WAIT = (frame + 2) at the board's own clock / frame rate (BOARD_TIMING).
    HISCORE_INIT_FRAME = {"vigilant": 20, "kikcubic": 30, "buccanrs": 97, "buccanrsa": 97, "buccanrsb": 97, "bowmen": 20,
                          "matchit": 32}
    # sets with no hiscore.dat entry whose post-init table matches a parent's byte for byte at the same address (MAME)
    HISCORE_FROM = {"captainx": "buccanrs", "matchitb": "matchit", "shisena": "shisen"}
    # buccanrsb: the buccanrs table, 5 bytes later (E373, same sentinels 20 / 4F, same boot writes; MAME 2026-12-10)
    HISCORE_OWN = {"buccanrsb": ["@:maincpu,program,e373,46,20,4f"]}
    # board clock (pll_switch set) and frame rate per machine (MAME screen set_raw)
    BOARD_TIMING = {
        "vigilant": (36_864_000, 6_144_000 / (384 * 284)),
        "buccanrs": (36_864_000, 6_144_000 / (384 * 284)),
        "captainx": (36_864_000, 6_144_000 / (384 * 284)),
        "kikcubic": (48_000_000, 8_000_000 / (512 * 284)),
        "bowmen":   (36_000_000, 6_000_000 / (384 * 284)),
        "shisen":   (48_000_000, 12_000_000 / (768 * 284)),
    }

    def __init__(self):
        super().__init__()
        for name, lines in self.HISCORE_OWN.items():
            self.hiscores.setdefault(name, lines)

    def hiscore_xml(self, g):
        self.CLK_HZ, self.FRAME_HZ = self.BOARD_TIMING[g["machine"]]
        return super().hiscore_xml(g)
    FOUR_PLAYERS = True
    PORT_SLOTS = 6

    def pre_place(self, segs, g, variant):
        """maincpu region bytes 0x8000-0xFFFF are never read on the vigilant.cpp boards: cut loads to the fixed 32 KB."""
        if g["machine"] == "shisen":
            return segs
        out = []
        for s in segs:
            if s["region"] == "maincpu" and s["dst"] < 0x8000 < s["dst"] + s["len"]:
                s = dict(s, len=0x8000 - s["dst"])
            out.append(s)
        return out

    def port_fixup(self, g, ports):
        """PORT_SERVICE over several bits (any of them enters service mode): one-bit Service Mode DIP, rest idle."""
        out = {}
        for tag, fields in ports.items():
            nf = []
            for f in fields:
                m = f["mask"]
                if f["kind"] == "dip" and f["name"] == "Service Mode" and (m + (m & -m)) & m:
                    b = m & -m
                    nf.append(dict(f, mask=b, default=f["default"] & b, settings=[(v & b, n) for v, n in f["settings"]]))
                    nf.append(dict(mask=m & ~b, kind="unused", default=f["default"] & m & ~b))
                else:
                    nf.append(f)
            out[tag] = nf
        return out


if __name__ == "__main__":
    Core().main(sys.argv)
