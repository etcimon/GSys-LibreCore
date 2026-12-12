#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""run_cts_remote.py — Remote ovh_calltorch runner & A/B Verilator-Lua benchmark
for the 1,290-test CTS-0..CTS-5 isolated SV suite + Rust Vulkan 1.4 3D engine ref.

Uses the repository's authorized testharness_proxy.Remote SSH ControlMaster transport.
"""
from __future__ import annotations

import sys
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "verif" / "regress" / "remote"))
from testharness_proxy import HOST, Remote  # noqa: E402

REMOTE_DIR = f"/opt/testharness/work/apu-cts-isolated-{uuid.uuid4().hex[:12]}"


def main() -> None:
    print(f"[cts-remote] {HOST}:{REMOTE_DIR}", flush=True)
    r = Remote(HOST, verbose=False)
    try:
        r.run(f"mkdir -p {REMOTE_DIR}/verif/apu {REMOTE_DIR}/corev_apu/apu/include {REMOTE_DIR}/verif/regress/remote")
        sync_pairs = [
            (ROOT / "verif/apu/", f"{REMOTE_DIR}/verif/apu/", ["--exclude=target/", "--exclude=local_*.json"]),
            (ROOT / "corev_apu/apu/include/g6lc_apu_bitops_pkg.sv", f"{REMOTE_DIR}/corev_apu/apu/include/", None),
            (ROOT / "corev_apu/apu/include/g6lc_apu_sh_op_lut_pkg.sv", f"{REMOTE_DIR}/corev_apu/apu/include/", None),
            (ROOT / "corev_apu/apu/include/g6lc_apu_vn_pkg.sv", f"{REMOTE_DIR}/corev_apu/apu/include/", None),
            (ROOT / "corev_apu/apu/include/g6lc_apu_sku_pkg.sv", f"{REMOTE_DIR}/corev_apu/apu/include/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_bc_dec.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_tex_unit.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_tile_buf.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_doneq.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_tess_unit.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "corev_apu/apu/g6lc_apu_gs_asm.sv", f"{REMOTE_DIR}/corev_apu/apu/", None),
            (ROOT / "verif/regress/remote/g6lc_tuning_policy.py", f"{REMOTE_DIR}/verif/regress/remote/", None),
            (ROOT / "verif/regress/remote/g6lc_tuning_driver.lua", f"{REMOTE_DIR}/verif/regress/remote/", None),
        ]
        for src, dst, extra in sync_pairs:
            src_s = str(src) + ("/" if src.is_dir() else "")
            r.rsync(src_s, f"{HOST}:{dst}", extra=extra)

        remote_script = f"""set -euo pipefail
export PATH="/home/ubuntu/.cargo/bin:/opt/testharness/toolchains/lua-5.4.7/bin:/opt/testharness/toolchains/gcc-16.2.0-znver4/bin:$PATH"
export CVA6_REPO_DIR="{REMOTE_DIR}"
cd "{REMOTE_DIR}"
find corev_apu verif -type f -print0 | sort -z | xargs -0 sha256sum > sources.sha256
exec > >(tee run.log) 2>&1

echo "=== 1. Lua 5.4.7 Policy Evaluation (apu_cts_isolated_perf.lua) ==="
LUA_FLAGS=$(python3 verif/regress/remote/g6lc_tuning_policy.py \\
  --plan-vlt-flags \\
  --plugin verif/apu/verilator/apu_cts_isolated_perf.lua \\
  --prefix Vtb_g6lc_apu_cts_runner \\
  --command "verilator --cc --exe")
echo "Planned Lua flags: $LUA_FLAGS"

echo "=== 2. Build & Benchmark (A) Baseline Stock Verilator v5.008 ==="
VLT_STOCK=/opt/testharness/toolchains/verilator-v5.008/bin/verilator
$VLT_STOCK --cc --exe --build -j 2 --stats \\
  -Mdir cts_mdir_base \\
  verif/apu/verilator/apu_cts_isolated.vlt \\
  -f verif/apu/sv/Flist.apu_cts_isolated \\
  "{REMOTE_DIR}/verif/apu/sv/cts_runner_main.cpp" \\
  --top-module tb_g6lc_apu_cts_runner >/dev/null
BASE_BIN_KB=$(du -k cts_mdir_base/Vtb_g6lc_apu_cts_runner | awk '{{print $1}}')
BASE_OUT=$(cts_mdir_base/Vtb_g6lc_apu_cts_runner --repeat 2000 --dump-json cts_sv_base.json)
echo "BASE_BIN_KB=$BASE_BIN_KB"
echo "$BASE_OUT"

echo "=== 3. Build & Benchmark (B) g6lc Verilator + Custom Lua Policy ==="
VLT_G6LC=/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/bin/verilator
$VLT_G6LC --cc --exe --build -j 2 --stats $LUA_FLAGS \\
  -CFLAGS "-march=native -O3 -fno-semantic-interposition" \\
  -MAKEFLAGS "OPT_FAST=-O3 OPT_SLOW=-O1 OPT_GLOBAL=-O2" \\
  -Mdir cts_mdir_lua \\
  verif/apu/verilator/apu_cts_isolated.vlt \\
  -f verif/apu/sv/Flist.apu_cts_isolated \\
  "{REMOTE_DIR}/verif/apu/sv/cts_runner_main.cpp" \\
  --top-module tb_g6lc_apu_cts_runner >/dev/null
LUA_BIN_KB=$(du -k cts_mdir_lua/Vtb_g6lc_apu_cts_runner | awk '{{print $1}}')
LUA_OUT=$(cts_mdir_lua/Vtb_g6lc_apu_cts_runner --repeat 2000 --dump-json cts_sv_lua.json)
echo "LUA_BIN_KB=$LUA_BIN_KB"
echo "$LUA_OUT"
echo "--- Verilator stats (case_table / clock_skip / prio) ---"
grep -iE "case.?table|clock.?skip|prio" cts_mdir_lua/Vtb_g6lc_apu_cts_runner__stats.txt || true

echo "=== 4. Build & Run Rust Local 3D Engine Ref (Mesa Lavapipe Vulkan 1.4) ==="
cargo run --release --manifest-path "{REMOTE_DIR}/verif/apu/rust/Cargo.toml" -- \\
  --compare-sv cts_sv_lua.json --dump-json cts_rust_remote.json

echo "=== 5. Check subgroup counts and digests ==="
python3 - << 'PY'
import json
b = json.load(open('cts_sv_base.json'))
l = json.load(open('cts_sv_lua.json'))
r = json.load(open('cts_rust_remote.json'))
for result in (b, l, r):
    if result['run'] != 1290 or result['match'] != result['run'] or result['mismatch']:
        raise SystemExit('incomplete or failing sweep')
    if result['suite_fnv1a64'] != r['suite_fnv1a64']:
        raise SystemExit('aggregate digest mismatch')
for result in (b, l):
    if not result['live_rtl_checks'] or result['live_rtl_checks'] != result['live_rtl_pass']:
        raise SystemExit('missing or failing live checks')
for i in range(1, 32):
    k = str(i)
    for field in ('count', 'match', 'fnv1a64'):
        if not b['subgroups'][k][field] == l['subgroups'][k][field] == r['subgroups'][k][field]:
            raise SystemExit(f'subgroup {{k}}: {{field}} mismatch')
speedup = l['kcyc_per_s'] / b['kcyc_per_s'] if b['kcyc_per_s'] > 0 else 0.0
print(f"PARITY_ALL_31_SUBGROUPS=PASS suite_fnv1a64={{l['suite_fnv1a64']}}")
print(f"SPEEDUP_LUA_OVER_STOCK={{speedup:.2f}}x (base={{b['kcyc_per_s']:.1f}} kcyc/s -> lua={{l['kcyc_per_s']:.1f}} kcyc/s)")
PY
"""
        r.run(remote_script, check=True)
    finally:
        r.close()


if __name__ == "__main__":
    main()
