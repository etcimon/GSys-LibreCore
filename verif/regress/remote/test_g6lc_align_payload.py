#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Remote differential fixture for the opt-in padded payload DFG pass."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile


FLAG = "-fdfg-peephole-align-payload"
CASES = ((65, 1, 64), (77, 23, 41), (96, 32, 64), (100, 24, 76), (128, 31, 17))


def emit(compiler, root, name, source, enabled):
    model = root / name
    sv = root / f"{name}.sv"
    sv.write_text(source)
    subprocess.run([compiler, "--cc", "--stats", "--top-module", "probe", "--Mdir", model,
                    *([FLAG] if enabled else []), "--exe", root / "main.cpp", sv], check=True)
    stats = (model / "Vprobe__stats.txt").read_text()
    hits = sum(map(int, re.findall(r"aligned payloads\s+(\d+)", stats)))
    return model, hits


def check(compiler):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        ports = ["input logic [31:0] data", "input logic [15:0] amount"]
        assigns = []
        checks = []
        for i, (width, bits, pos) in enumerate(CASES):
            ports.extend([f"output logic [{width-1}:0] y{i}", f"output logic sticky{i}"])
            assigns.append(f"assign y{i} = ({width}'(data[{bits-1}:0]) << {pos}) >> amount;")
            assigns.append(f"assign sticky{i} = |y{i}[22:0];")
            checks.append(f"""
            for (int b = 0; b < {width}; ++b) {{
                int src = b + int(m.amount) - {pos};
                bool bit = src >= 0 && src < {bits} && ((m.data >> src) & 1U);
                if (((m.y{i}[b/32] >> (b%32)) & 1U) != bit) return {i+1};
            }}
            if (m.sticky{i} != bool(m.y{i}[0] & 0x7fffffU)) return 20;
            """)
        source = f"module probe({', '.join(ports)});\n" + "\n".join(assigns) + "\nendmodule\n"
        (root / "main.cpp").write_text("""
#include "Vprobe.h"
int main() {
    Vprobe m;
    for (unsigned i = 0; i < 256; ++i) {
        m.data = i < 32 ? 1U << i : i == 32 ? ~0U : i * 2654435761U;
        for (unsigned n = 0; n <= 257; ++n) {
            m.amount = n == 257 ? 65535 : n;
            m.eval();
            %s
        }
    }
}
""" % "\n".join(checks))
        # Move the FMA-sized payload one bit without changing the independent oracle.
        mutated = source.replace("<< 76)", "<< 75)")
        assert mutated != source
        for name, design in (("off", source), ("on", source), ("wrong_bit", mutated)):
            enabled = name != "off"
            model, hits = emit(compiler, root, name, design, enabled)
            print(model.name, "aligned payloads", hits, flush=True)
            assert hits == (len(CASES) if enabled else 0)
            subprocess.run(["make", "-s", "-j2", "-f", "Vprobe.mk", "OBJCACHE="],
                           cwd=model, check=True)
            status = subprocess.run([model / "Vprobe"]).returncode
            assert status == (4 if name == "wrong_bit" else 0), (name, status)

        negative = """module probe(input logic [32:0] x, input logic [31:0] s,
            output logic [99:0] a,b,c,d,e,f);
            assign a = ({76'h1,x[23:0]} << 30) >> s[6:0];
            assign b = (100'(x[23:0]) << 77) >> s[6:0];
            assign c = (100'(x) << 65) >> s[6:0];
            assign d = (100'(x[23:0]) << 76) >> s;
            assign e = 100'(x[23:0]) << 76;
            assign f = e >> s[6:0];
        endmodule
        """
        _, hits = emit(compiler, root, "reject", negative, True)
        assert hits == 0, "accepted padding, truncation, payload, count or sharing mutation"
        print("aligned payloads: both images matched; caught wrong bit; rejected five shapes")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
