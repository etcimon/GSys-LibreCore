#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Run on the remote builder with a scratch verilator_bin."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def tree(start, size):
    if size == 1:
        return f"4'd{start}"
    half = size // 2
    guard = " | ".join(f"x[{15-i}]" for i in range(start, start + half))
    return f"(({guard}) ? {tree(start, half)} : {tree(start + half, half)})"


def check(compiler):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        sv = root / "probe.sv"
        main = root / "main.cpp"
        main.write_text(r"""
#include "Vprobe.h"
int main() {
    Vprobe m;
    unsigned prev = 0;
    for (unsigned x = 0; x < 65536; ++x) {
        m.x = x;
        m.wide = x == 0 ? 0 : x <= 62 ? 1ULL << (x - 1) : x * 0x9e3779b97f4a7c15ULL;
        m.clk = 0;
        m.eval();
        unsigned rank = 0;
        while (rank < 15 && !(x & (0x8000U >> rank))) ++rank;
        unsigned desc = 0;
        for (unsigned i = 0; i < 16; ++i) if (x & (1U << i)) desc = 16 - i;
        unsigned wide = 99;
        for (unsigned i = 0; i < 62; ++i) if (m.wide & (1ULL << i)) wide = 68 - i;
        if (m.c != wide) return 3;
        if (m.a != rank || m.b != desc || (x && m.q != prev)) return 1;
        m.clk = 1;
        m.eval();
        prev = rank ^ desc;
        if (m.q != prev) return 2;
    }
}
""")
        chain = "".join(f"x[{i}] ? 5'd{16-i} : " for i in reversed(range(16))) + "5'd0"
        wide = "".join(f"wide[{i}] ? 7'd{68-i} : " for i in reversed(range(62))) + "7'd99"
        source = f"""module probe(input logic clk, input logic [15:0] x,
            input logic [63:0] wide, output logic [6:0] c,
            output logic [3:0] a, output logic [4:0] b, q);
            assign a = {tree(0, 16)};
            assign b = {chain};
            assign c = {wide};
            always_ff @(posedge clk) q <= {{1'b0,a}} ^ b;
        endmodule
        """
        for name, text, hits in (
            ("off", source, 0), ("on", source, 3),
            ("bad_guard", source.replace("x[15] | x[14]", "x[15] | x[10]", 1), 2),
            ("bad_code", source.replace("5'd10 :", "5'd17 :"), 2),
            ("scattered", source.replace("wide[30]", "wide[63]"), 2),
        ):
            sv.write_text(text)
            out = root / name
            flags = [] if name == "off" else ["-fdfg-peephole-priority-scan"]
            subprocess.run([compiler, "--cc", "--stats", "--Mdir", out, *flags,
                            "--exe", main, sv], check=True)
            stats = (out / "Vprobe__stats.txt").read_text()
            count = sum(map(int, re.findall(r"priority scans\s+(\d+)", stats)))
            print(name, count, flush=True)
            assert count == hits, (name, count, hits)
            if name in ("off", "on"):
                subprocess.run(["make", "-s", "-j2", "-f", "Vprobe.mk", "OBJCACHE="],
                               cwd=out, check=True)
                subprocess.run([out / "Vprobe"], check=True)


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
