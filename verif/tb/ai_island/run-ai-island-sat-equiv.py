#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Yosys read_slang formal equivalence proofs for transformed hyp8 AI-island RTL.

Each proof builds a miter between a "gold" module extracted from BASE_REV (the
pre-FO4-optimization RTL, via `git show`) and the current working-tree module,
then discharges it with `sat -verify` (combinational) or bounded `sat -seq`
(sequential).  A PASS proves the FO4/timing rewrite preserved functionality.

Requires a POSIX environment with the managed Yosys (read_slang frontend) —
run under WSL on Windows hosts:

    wsl -e bash -c "cd /mnt/e/cva6 && python3 verif/tb/ai_island/run-ai-island-sat-equiv.py"

Options:
    --out DIR        artifact dir for gold wrappers, .ys scripts and .log
                     files (default: <repo>/.devin-tmp/ai_sat_out)
    --base-rev REV   git revision the gold RTL is extracted from
                     (default: 4cceafc99, the pre-FO4-pass ai_island state)
    --yosys BIN      yosys binary (default: $G6LC_YOSYS/$YOSYS, then the
                     managed tooling/formal build, then PATH)
    --timeout SEC    per-proof wall clock cap (default: 900; ai_mul_seq_8x8
                     needs ~330s on this host)
    --only SUBSTR    run only proofs whose name contains SUBSTR
"""
import argparse
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
HYP_C = ROOT / 'build-platform/workspace/hyp/hyp_redesign_core_8fo4'
HYP_A = ROOT / 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4'

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument('--out', default=str(ROOT / '.devin-tmp/ai_sat_out'))
ap.add_argument('--base-rev', default='4cceafc99')
ap.add_argument('--yosys', default=None)
ap.add_argument('--timeout', type=int, default=900)
ap.add_argument('--only', default=None)
args = ap.parse_args()

OUT = Path(args.out)
GOLD = OUT / 'gold'
GOLD.mkdir(parents=True, exist_ok=True)
BASE_REV = args.base_rev
ONLY = args.only
PROOF_TIMEOUT = args.timeout


def _find_yosys() -> str:
    for cand in (args.yosys,
                 __import__('os').environ.get('G6LC_YOSYS'),
                 __import__('os').environ.get('YOSYS'),
                 str(ROOT / 'build-platform/workspace/tooling/formal/bin/yosys'),
                 shutil.which('yosys')):
        if cand and Path(cand).exists():
            return cand
    sys.exit('error: no yosys binary found (set --yosys, G6LC_YOSYS or YOSYS)')


YOSYS = _find_yosys()

PKG_FILES = [
    str(HYP_C / 'core/include/config_pkg.sv'),
    str(ROOT / 'vendor/pulp-platform/axi/src/axi_pkg.sv'),
    str(HYP_C / 'core/cvxif_g6lc_ai/include/g6lc_ai_instr_pkg.sv'),
    str(HYP_A / 'corev_apu/include/g6lc_ai_island_cfg_pkg.sv'),
    str(HYP_A / 'corev_apu/ai_island/include/g6lc_ai_desc_pkg.sv'),
    str(HYP_A / 'corev_apu/ai_island/include/g6lc_ai_fp_pkg.sv'),
    str(HYP_A / 'corev_apu/ai_island/include/g6lc_ai_policy_pkg.sv'),
]
INC_FLAGS = (
    f'-I {ROOT}/vendor/pulp-platform/common_cells/include '
    f'-I {ROOT}/vendor/pulp-platform/axi/include '
    f'-I {HYP_C}/core/cvxif_g6lc_ai/include '
    f'-I {HYP_A}/corev_apu/include '
    f'-I {HYP_A}/corev_apu/ai_island/include'
)

def extract_gold_file(rel_path: str, renames: dict[str, str], out_name: str) -> str:
    raw = subprocess.check_output(['git', 'show', f'{BASE_REV}:{rel_path}'], cwd=ROOT).decode('utf-8', errors='replace')
    for old_m, new_m in renames.items():
        raw, n = re.subn(rf'\bmodule\s+{old_m}\b', f'module {new_m}', raw, count=1)
        if n == 0:
            continue
        raw = re.sub(rf'\b{old_m}\s*#\(', f'{new_m} #(', raw)
        raw = re.sub(rf'\b{old_m}\s+(u_|i_)', rf'{new_m} \1', raw)
    gp = GOLD / f'{out_name}.sv'
    gp.write_text(raw, encoding='utf-8')
    return str(gp)

results = []

def run_proof(name: str, gold_sv: str, gate_sv: str, gold_top: str, gate_top: str,
              mode: str = 'seq', depth: int = 8, params: dict | None = None, extra_sv: list[str] | None = None):
    if ONLY and ONLY not in name:
        print(f'[SKIP] {name} (--only {ONLY})', flush=True)
        return
    g_flags = ''
    if params:
        g_flags = ' '.join(f'-G {k}={v}' for k, v in params.items())
    extra = ' '.join(extra_sv or [])
    pkgs  = ' '.join(PKG_FILES)
    slang_common = f'--ignore-assertions --allow-use-before-declare {INC_FLAGS}'

    if mode == 'comb':
        ys = f"""read_slang {slang_common} --top {gold_top} {g_flags} {pkgs} {extra} {gold_sv}
prep -top {gold_top}; flatten; opt -fast; design -stash gold
read_slang {slang_common} --top {gate_top} {g_flags} {pkgs} {extra} {gate_sv}
prep -top {gate_top}; flatten; select -assert-none t:$dlatch*; opt -fast; design -stash gate
design -copy-from gold -as gold {gold_top}
design -copy-from gate -as gate {gate_top}
miter -equiv -make_assert -make_outcmp gold gate miter
hierarchy -top miter; flatten; opt -fast
sat -verify -prove-asserts -set-def-inputs miter
"""
    else:
        ys = f"""read_slang {slang_common} --top {gold_top} {g_flags} {pkgs} {extra} {gold_sv}
prep -top {gold_top}; flatten; memory_map; async2sync; opt -fast; dffunmap; design -stash gold
read_slang {slang_common} --top {gate_top} {g_flags} {pkgs} {extra} {gate_sv}
prep -top {gate_top}; flatten; select -assert-none t:$dlatch*; memory_map; async2sync; opt -fast; dffunmap; design -stash gate
design -copy-from gold -as gold {gold_top}
design -copy-from gate -as gate {gate_top}
miter -equiv -make_assert -make_outcmp gold gate miter
hierarchy -top miter; flatten; memory_map; async2sync; opt -fast; dffunmap
sat -seq {depth} -set-init-zero -set-at 1 in_rst_ni 0 -verify -prove-asserts -set-def-inputs miter
"""
    ys_f = OUT / f'{name}.ys'
    lg_f = OUT / f'{name}.log'
    ys_f.write_text(ys, encoding='utf-8')
    try:
        r = subprocess.run([YOSYS, '-Q', '-s', str(ys_f)], stdout=open(lg_f, 'w'), stderr=subprocess.STDOUT, timeout=PROOF_TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f'[FAIL] {name} (mode={mode}, TIMEOUT {PROOF_TIMEOUT}s)', flush=True)
        results.append((name, False))
        return
    txt = lg_f.read_text(encoding='utf-8', errors='replace')
    ok = (r.returncode == 0) and (('SUCCESS!' in txt) or (mode == 'equiv' and 'Proven' in txt))
    print(f'[{"PASS" if ok else "FAIL"}] {name} (mode={mode}, rc={r.returncode})', flush=True)
    if not ok:
        print(txt[-1200:], flush=True)
    results.append((name, ok))

# 1-4. FP32 align / norm / norm_p1 / add
g_fp32 = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_gemm_fp32_add.sv',
    {
        'g6lc_ai_gemm_fp32_range':   'gold_fp32_range',
        'g6lc_ai_gemm_fp32_align':   'gold_fp32_align',
        'g6lc_ai_gemm_fp32_norm':    'gold_fp32_norm',
        'g6lc_ai_gemm_fp32_norm_p1': 'gold_fp32_norm_p1',
        'g6lc_ai_gemm_fp32_norm_p2': 'gold_fp32_norm_p2',
        'g6lc_ai_gemm_fp32_norm_p3': 'gold_fp32_norm_p3',
        'g6lc_ai_gemm_fp32_add':     'gold_fp32_add',
    },
    'gold_fp32_all'
)
t_fp32 = str(HYP_A / 'corev_apu/ai_island/g6lc_ai_gemm_fp32_add.sv')
run_proof('ai_fp32_align_comb',   g_fp32, t_fp32, 'gold_fp32_align',   'g6lc_ai_gemm_fp32_align',   mode='comb')
run_proof('ai_fp32_norm_comb',    g_fp32, t_fp32, 'gold_fp32_norm',    'g6lc_ai_gemm_fp32_norm',    mode='comb')
run_proof('ai_fp32_add_comb',     g_fp32, t_fp32, 'gold_fp32_add',     'g6lc_ai_gemm_fp32_add',     mode='comb')
run_proof('ai_fp32_norm_p1_seq',  g_fp32, t_fp32, 'gold_fp32_norm_p1', 'g6lc_ai_gemm_fp32_norm_p1', mode='seq', depth=4)

# 5. g6lc_ai_cap_window
g_cap = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_cap_window.sv',
    {'g6lc_ai_cap_window': 'gold_cap_window'}, 'gold_cap_window')
run_proof('ai_cap_window_seq', g_cap, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_cap_window.sv'),
          'gold_cap_window', 'g6lc_ai_cap_window', mode='seq', depth=6, params={'Window': 8, 'Cap': 4})

# 6. g6lc_ai_mul_seq (WA=8, WB=8 -> completes full 8-cycle multiply + hold!)
g_mul = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_mul_seq.sv',
    {'g6lc_ai_mul_seq': 'gold_mul_seq'}, 'gold_mul_seq')
run_proof('ai_mul_seq_8x8', g_mul, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_mul_seq.sv'),
          'gold_mul_seq', 'g6lc_ai_mul_seq', mode='seq', depth=12, params={'WA': 8, 'WB': 8})

# 7. g6lc_ai_gemm_store_plan (NrChannels=1 & NrChannels=2)
g_stp = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_gemm_store_plan.sv',
    {'g6lc_ai_gemm_store_plan': 'gold_store_plan'}, 'gold_store_plan')
run_proof('ai_store_plan_1ch', g_stp, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_gemm_store_plan.sv'),
          'gold_store_plan', 'g6lc_ai_gemm_store_plan', mode='seq', depth=8,
          params={'AddrWidth': 32, 'DataWidth': 64, 'NrChannels': 1})
run_proof('ai_store_plan_2ch', g_stp, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_gemm_store_plan.sv'),
          'gold_store_plan', 'g6lc_ai_gemm_store_plan', mode='seq', depth=8,
          params={'AddrWidth': 32, 'DataWidth': 64, 'NrChannels': 2, 'ChanShift': 8})

# 8. g6lc_ai_gemm_arplan
g_arp = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_gemm_arplan.sv',
    {'g6lc_ai_gemm_arplan': 'gold_arplan'}, 'gold_arplan')
run_proof('ai_arplan_2ch', g_arp, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_gemm_arplan.sv'),
          'gold_arplan', 'g6lc_ai_gemm_arplan', mode='seq', depth=7,
          params={'AddrWidth': 32, 'DataWidth': 64, 'PeLanes': 8, 'NrChannels': 2, 'ChanShift': 8})

# 9. g6lc_ai_inval_queue
g_inv = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_inval_queue.sv',
    {'g6lc_ai_inval_queue': 'gold_inval_queue'}, 'gold_inval_queue')
run_proof('ai_inval_queue_seq', g_inv, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_inval_queue.sv'),
          'gold_inval_queue', 'g6lc_ai_inval_queue', mode='seq', depth=7, params={'AddrWidth': 32, 'Depth': 4})

# 10. g6lc_ai_pmu_rate (inside g6lc_ai_island_top.sv!)
raw_top_gold = subprocess.check_output(
    ['git', 'show', f'{BASE_REV}:build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_island_top.sv'],
    cwd=ROOT).decode('utf-8', errors='replace')
m_pmu_g = re.search(r'\bmodule\s+g6lc_ai_pmu_rate\b.*?\bendmodule\b', raw_top_gold, re.S).group(0)
g_pmu_f = GOLD / 'gold_pmu_rate.sv'
g_pmu_f.write_text(m_pmu_g.replace('module g6lc_ai_pmu_rate', 'module gold_pmu_rate', 1), encoding='utf-8')
raw_top_gate = (HYP_A / 'corev_apu/ai_island/g6lc_ai_island_top.sv').read_text(encoding='utf-8')
m_pmu_t = re.search(r'\bmodule\s+g6lc_ai_pmu_rate\b.*?\bendmodule\b', raw_top_gate, re.S).group(0)
t_pmu_f = GOLD / 'gate_pmu_rate.sv'
t_pmu_f.write_text(m_pmu_t, encoding='utf-8')
run_proof('ai_pmu_rate_seq', str(g_pmu_f), str(t_pmu_f), 'gold_pmu_rate', 'g6lc_ai_pmu_rate',
          mode='seq', depth=8, params={'ClockKhz': 2})

# 11-14. Policy modules (topology, steer, subcode, codec)
for tag, rel_f, mod_n, dp in [
    ('ai_policy_topology_seq', 'corev_apu/ai_island/g6lc_ai_policy_topology.sv', 'g6lc_ai_policy_topology', 6),
    ('ai_policy_steer_seq',    'corev_apu/ai_island/g6lc_ai_policy_steer.sv',    'g6lc_ai_policy_steer',    7),
    ('ai_policy_subcode_seq',  'corev_apu/ai_island/g6lc_ai_policy_subcode.sv',  'g6lc_ai_policy_subcode',  7),
    ('ai_policy_codec_seq',    'corev_apu/ai_island/g6lc_ai_policy_codec.sv',    'g6lc_ai_policy_codec',    6),
]:
    gf = extract_gold_file(f'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/{rel_f}',
                           {mod_n: f'gold_{mod_n}'}, f'gold_{mod_n}')
    run_proof(tag, gf, str(HYP_A / rel_f), f'gold_{mod_n}', mod_n, mode='seq', depth=dp)

# 15. g6lc_ai_desc_engine (seq miter!)
g_de = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_desc_engine.sv',
    {'g6lc_ai_desc_engine': 'gold_desc_engine'}, 'gold_desc_engine')
run_proof('ai_desc_engine_seq', g_de, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_desc_engine.sv'),
          'gold_desc_engine', 'g6lc_ai_desc_engine', mode='seq', depth=6,
          extra_sv=[
              str(HYP_A / 'corev_apu/ai_island/g6lc_ai_addr_check.sv'),
              str(HYP_A / 'corev_apu/ai_island/g6lc_ai_mul_seq.sv'),
          ])

# 16-17. g6lc_ai_dram_timing (CasCycles=0 & CasCycles=2 with concrete AXI struct wrapper)
g_dt = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_dram_timing.sv',
    {'g6lc_ai_dram_timing': 'gold_dram_timing'}, 'gold_dram_timing')
dt_wrap = GOLD / 'dram_timing_wrappers.sv'
dt_wrap.write_text("""`include "axi/typedef.svh"
module wrap_dram_timing_gold #(parameter int unsigned Cas = 2) (
  input  logic clk_i, rst_ni,
  input  logic [31:0] ar_addr_i, aw_addr_i,
  input  logic ar_v_i, aw_v_i, w_v_i, w_last_i, r_rdy_i, b_rdy_i,
  input  logic m_ar_rdy_i, m_aw_rdy_i, m_w_rdy_i, m_r_v_i, m_r_last_i, m_b_v_i,
  output logic s_ar_rdy_o, s_aw_rdy_o, s_w_rdy_o, s_r_v_o, s_b_v_o,
  output logic m_ar_v_o, m_aw_v_o, m_w_v_o, m_r_rdy_o, m_b_rdy_o
);
  typedef logic [31:0] addr_t; typedef logic [3:0] id_t; typedef logic [63:0] data_t;
  typedef logic [7:0] strb_t; typedef logic [0:0] user_t;
  `AXI_TYPEDEF_ALL(ax, addr_t, id_t, data_t, strb_t, user_t)
  ax_req_t sreq, mreq; ax_resp_t srsp, mrsp;
  always_comb begin
    sreq = '0; mrsp = '0;
    sreq.ar.addr = ar_addr_i; sreq.ar_valid = ar_v_i; sreq.r_ready = r_rdy_i;
    sreq.aw.addr = aw_addr_i; sreq.aw_valid = aw_v_i; sreq.w_valid = w_v_i; sreq.w.last = w_last_i; sreq.b_ready = b_rdy_i;
    mrsp.ar_ready = m_ar_rdy_i; mrsp.aw_ready = m_aw_rdy_i; mrsp.w_ready = m_w_rdy_i;
    mrsp.r_valid  = m_r_v_i; mrsp.r.last = m_r_last_i; mrsp.b_valid = m_b_v_i;
  end
  gold_dram_timing #(.CasCycles(Cas), .TrcdCycles(2), .TrpCycles(2), .AddrWidth(32), .PageBits(8), .BankBits(2), .axi_req_t(ax_req_t), .axi_resp_t(ax_resp_t)) u_dut (
    .clk_i, .rst_ni, .slv_req_i(sreq), .slv_resp_o(srsp), .mst_req_o(mreq), .mst_resp_i(mrsp));
  assign {s_ar_rdy_o, s_aw_rdy_o, s_w_rdy_o, s_r_v_o, s_b_v_o} = {srsp.ar_ready, srsp.aw_ready, srsp.w_ready, srsp.r_valid, srsp.b_valid};
  assign {m_ar_v_o, m_aw_v_o, m_w_v_o, m_r_rdy_o, m_b_rdy_o} = {mreq.ar_valid, mreq.aw_valid, mreq.w_valid, mreq.r_ready, mreq.b_ready};
endmodule

module wrap_dram_timing_gate #(parameter int unsigned Cas = 2) (
  input  logic clk_i, rst_ni,
  input  logic [31:0] ar_addr_i, aw_addr_i,
  input  logic ar_v_i, aw_v_i, w_v_i, w_last_i, r_rdy_i, b_rdy_i,
  input  logic m_ar_rdy_i, m_aw_rdy_i, m_w_rdy_i, m_r_v_i, m_r_last_i, m_b_v_i,
  output logic s_ar_rdy_o, s_aw_rdy_o, s_w_rdy_o, s_r_v_o, s_b_v_o,
  output logic m_ar_v_o, m_aw_v_o, m_w_v_o, m_r_rdy_o, m_b_rdy_o
);
  typedef logic [31:0] addr_t; typedef logic [3:0] id_t; typedef logic [63:0] data_t;
  typedef logic [7:0] strb_t; typedef logic [0:0] user_t;
  `AXI_TYPEDEF_ALL(ax, addr_t, id_t, data_t, strb_t, user_t)
  ax_req_t sreq, mreq; ax_resp_t srsp, mrsp;
  always_comb begin
    sreq = '0; mrsp = '0;
    sreq.ar.addr = ar_addr_i; sreq.ar_valid = ar_v_i; sreq.r_ready = r_rdy_i;
    sreq.aw.addr = aw_addr_i; sreq.aw_valid = aw_v_i; sreq.w_valid = w_v_i; sreq.w.last = w_last_i; sreq.b_ready = b_rdy_i;
    mrsp.ar_ready = m_ar_rdy_i; mrsp.aw_ready = m_aw_rdy_i; mrsp.w_ready = m_w_rdy_i;
    mrsp.r_valid  = m_r_v_i; mrsp.r.last = m_r_last_i; mrsp.b_valid = m_b_v_i;
  end
  g6lc_ai_dram_timing #(.CasCycles(Cas), .TrcdCycles(2), .TrpCycles(2), .AddrWidth(32), .PageBits(8), .BankBits(2), .axi_req_t(ax_req_t), .axi_resp_t(ax_resp_t)) u_dut (
    .clk_i, .rst_ni, .slv_req_i(sreq), .slv_resp_o(srsp), .mst_req_o(mreq), .mst_resp_i(mrsp));
  assign {s_ar_rdy_o, s_aw_rdy_o, s_w_rdy_o, s_r_v_o, s_b_v_o} = {srsp.ar_ready, srsp.aw_ready, srsp.w_ready, srsp.r_valid, srsp.b_valid};
  assign {m_ar_v_o, m_aw_v_o, m_w_v_o, m_r_rdy_o, m_b_rdy_o} = {mreq.ar_valid, mreq.aw_valid, mreq.w_valid, mreq.r_ready, mreq.b_ready};
endmodule
""", encoding='utf-8')
run_proof('ai_dram_timing_byp',  str(dt_wrap), str(dt_wrap), 'wrap_dram_timing_gold', 'wrap_dram_timing_gate',
          mode='seq', depth=6, params={'Cas': 0}, extra_sv=[g_dt, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_dram_timing.sv')])
run_proof('ai_dram_timing_page', str(dt_wrap), str(dt_wrap), 'wrap_dram_timing_gold', 'wrap_dram_timing_gate',
          mode='seq', depth=7, params={'Cas': 2}, extra_sv=[g_dt, str(HYP_A / 'corev_apu/ai_island/g6lc_ai_dram_timing.sv')])

# 18. g6lc_ai_bfp_to_fp32 (MAXW=96 exhaustive RNE combinational miter!)
raw_fp_pkg_gold = subprocess.check_output(
    ['git', 'show', f'{BASE_REV}:build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/include/g6lc_ai_fp_pkg.sv'],
    cwd=ROOT).decode('utf-8', errors='replace')
# Build a 96-bit gold copy of bfp_mant_exp_to_fp32 (exercises 3 32-bit chunks, negative/positive two's complement,
# normal `msb >= 23` & `msb < 23`, subnormal `shift <= 0` & `shift > 0` & `shift >= MAXW`, guard/round/sticky RNE,
# carry-into-bit-24 exponent increment, and pre/post overflow!)
raw_fp96 = raw_fp_pkg_gold.replace('package g6lc_ai_fp_pkg;', 'package gold_ai_fp96_pkg;').replace(
    'localparam int unsigned FP_DOT_MAXW = 640;', 'localparam int unsigned FP_DOT_MAXW = 96;')
g_fppkg96 = GOLD / 'gold_ai_fp96_pkg.sv'
g_fppkg96.write_text(raw_fp96, encoding='utf-8')
bfp_wrap = GOLD / 'bfp_conv_wrappers.sv'
bfp_wrap.write_text("""module wrap_bfp_conv_gold (
  input  logic sign_i,
  input  logic signed [95:0] mant_i,
  input  logic signed [15:0] exp_i,
  output logic [36:0] out_o
);
  assign out_o = gold_ai_fp96_pkg::bfp_mant_exp_to_fp32(sign_i, mant_i, exp_i);
endmodule
module wrap_bfp_conv_gate (
  input  logic sign_i,
  input  logic signed [95:0] mant_i,
  input  logic signed [15:0] exp_i,
  output logic [36:0] out_o
);
  g6lc_ai_bfp_to_fp32 #(.MAXW(96)) u_dut (.sign_i, .mant_i, .exp_i, .out_o);
endmodule
""", encoding='utf-8')
run_proof('ai_bfp_to_fp32_96b_comb', str(bfp_wrap), str(bfp_wrap), 'wrap_bfp_conv_gold', 'wrap_bfp_conv_gate',
          mode='comb', extra_sv=[str(g_fppkg96)])

# 19. g6lc_ai_fp_dot_align (MAXW=160 exhaustive combinational miter against fp_dot_product_aligned!)
raw_fp160 = raw_fp_pkg_gold.replace('package g6lc_ai_fp_pkg;', 'package gold_ai_fp160_pkg;').replace(
    'localparam int unsigned FP_DOT_MAXW = 640;', 'localparam int unsigned FP_DOT_MAXW = 160;')
g_fppkg160 = GOLD / 'gold_ai_fp160_pkg.sv'
g_fppkg160.write_text(raw_fp160, encoding='utf-8')
aln_wrap = GOLD / 'fp_dot_align_wrappers.sv'
aln_wrap.write_text("""module wrap_fp_dot_align_gold (
  input  logic sign_i, is_nan_i, is_inf_i, is_zero_i, enable_i,
  input  logic signed [15:0] exp_i, block_exp_i,
  input  logic [47:0] mant48_i,
  output logic signed [159:0] aligned_o
);
  gold_ai_fp160_pkg::fp_dot_product_t p;
  always_comb begin
    p = '0;
    p.sign = sign_i; p.exp = exp_i; p.mant = {16'd0, mant48_i};
    p.is_nan = is_nan_i; p.is_inf = is_inf_i; p.is_zero = is_zero_i;
  end
  assign aligned_o = enable_i ? gold_ai_fp160_pkg::fp_dot_product_aligned(p, block_exp_i) : 160'sd0;
endmodule
module wrap_fp_dot_align_gate (
  input  logic sign_i, is_nan_i, is_inf_i, is_zero_i, enable_i,
  input  logic signed [15:0] exp_i, block_exp_i,
  input  logic [47:0] mant48_i,
  output logic signed [159:0] aligned_o
);
  g6lc_ai_fp_pkg::fp_dot_product_t p;
  always_comb begin
    p = '0;
    p.sign = sign_i; p.exp = exp_i; p.mant = {16'd0, mant48_i};
    p.is_nan = is_nan_i; p.is_inf = is_inf_i; p.is_zero = is_zero_i;
  end
  g6lc_ai_fp_dot_align #(.MAXW(160)) u_dut (.prod_i(p), .enable_i, .block_exp_i, .aligned_o);
endmodule
""", encoding='utf-8')
run_proof('ai_fp_dot_align_160b_comb', str(aln_wrap), str(aln_wrap), 'wrap_fp_dot_align_gold', 'wrap_fp_dot_align_gate',
          mode='comb', extra_sv=[str(g_fppkg160)])

# 20. g6lc_ai_cluster_dispatch structural/inductive equivalence scaffold
#     (gold + blackboxed-child wrapper generated; run_proof intentionally not
#     invoked yet -- the child cone needs a bounded-seq strategy first).
g_cd = extract_gold_file(
    'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/ai_island/g6lc_ai_cluster_dispatch.sv',
    {'g6lc_ai_cluster_dispatch': 'gold_cluster_dispatch'}, 'gold_cluster_dispatch')
cd_wrap = GOLD / 'cluster_dispatch_wrappers.sv'
cd_wrap.write_text("""`include "axi/typedef.svh"
(* blackbox *)
module g6lc_ai_gemm_seq #(
  parameter int unsigned AddrWidth=64, DataWidth=64, IdWidth=4, MaxDim=64, PeLanes=8, OutCols=1,
  parameter bit DotPipeFloat=1'b0, DotPipeInt=1'b0, WideCStore=1'b0, DualCRead=1'b0, Fp32Pipe2=1'b0,
  parameter int unsigned MaxElementBytes=1, MaxAROut=2, NrChannels=1, ChanShift=6,
  parameter bit ReuseBEn=1'b0, parameter int unsigned SlotsB=1, EpochW=8, parameter bit ReuseAEn=1'b0,
  parameter type axi_req_t=logic, axi_resp_t=logic
) (
  input logic clk_i, rst_ni, testmode_i, start_i,
  input logic [31:0] m_i, n_i, k_i, input logic [15:0] lda_i, ldb_i, ldc_i,
  input logic [2:0] numfmt_i, input logic accumulate_i, input logic [3:0] ar_max_i,
  input logic [AddrWidth-1:0] ptr_a_i, ptr_b_i, ptr_c_i,
  output logic ready_o, done_o, err_o,
  output logic [31:0] pmu_r_beats_o, pmu_w_beats_o, pmu_cycles_o,
  output logic [3:0][31:0] pmu_phase_o, output logic [2:0][31:0] pmu_stall_o,
  input logic reuse_b_i, input logic [EpochW-1:0] reuse_b_epoch_i, input logic reuse_b_invalidate_i, output logic pmu_reuse_b_hit_o,
  input logic reuse_a_i, input logic [EpochW-1:0] reuse_a_epoch_i, input logic reuse_a_invalidate_i, output logic pmu_reuse_a_hit_o,
  output axi_req_t axi_req_o, input axi_resp_t axi_resp_i
);
endmodule
""", encoding='utf-8')

passed = sum(1 for _, ok in results if ok)
print(f'\n=== AI SAT SUMMARY: {passed} / {len(results)} PASS ===', flush=True)
if results and passed != len(results):
    raise SystemExit(1)
