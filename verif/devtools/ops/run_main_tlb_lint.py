#!/usr/bin/env python3
"""Remote Verilator lint + functional overlap-eviction test for main-tree core/cva6_mmu/cva6_tlb.sv + commit_stage.sv."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

core = data / 'main-core-lint' / 'core'
tb_sv = out / 'tb_main_tlb_ovl.sv'
tb_sv.write_text("""`include "g6lc_core_types.svh"
module tb_main_tlb_ovl;
  import ariane_pkg::*;
  localparam config_pkg::cva6_cfg_t C = build_config_pkg::build_config(cva6_config_pkg::cva6_cfg);
  typedef struct packed {
    logic [C.PPNW-1:0] ppn;
    logic [1:0] rsw;
    logic d, a, g, u, x, w, r, v;
    logic [1:0] pbmt;
    logic n;
    logic [6:0] reserved;
  } pte_cva6_t;
  typedef struct packed {
    logic valid;
    logic [C.PtLevels-2:0][0:0] is_page;
    logic [C.VpnLen-1:0] vpn;
    logic [C.ASID_WIDTH-1:0] asid;
    logic [C.VMID_WIDTH-1:0] vmid;
    logic [0:0] hart;
    logic [0:0] v_st_enbl;
    pte_cva6_t content;
    pte_cva6_t g_content;
    logic is_napot_64k;
  } tlb_upd_t;
  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  task tick(); @(posedge clk); #1; endtask

  tlb_upd_t upd = '0;
  logic lu_acc = 0, lu_hit;
  logic [C.VLEN-1:0] lu_va = '0;
  pte_cva6_t lu_pte, lu_gpte;
  logic [C.PtLevels-2:0] lu_is_pg;

  cva6_tlb #(
    .CVA6Cfg(C), .pte_cva6_t(pte_cva6_t), .tlb_update_cva6_t(tlb_upd_t),
    .TLB_ENTRIES(16), .HYP_EXT(0)
  ) i_tlb (
    .clk_i(clk), .rst_ni(rst_n), .flush_i(1'b0), .flush_vvma_i(1'b0), .flush_gvma_i(1'b0),
    .s_st_enbl_i(1'b1), .g_st_enbl_i(1'b0), .v_i(1'b0),
    .update_i(upd), .lu_access_i(lu_acc), .lu_asid_i('0), .lu_vmid_i('0), .lu_hart_i('0),
    .lu_vaddr_i(lu_va), .lu_content_o(lu_pte), .lu_g_content_o(lu_gpte),
    .asid_to_be_flushed_i('0), .vmid_to_be_flushed_i('0),
    .vaddr_to_be_flushed_i('0), .gpaddr_to_be_flushed_i('0),
    .lu_is_page_o(lu_is_pg), .lu_hit_o(lu_hit)
  );

  initial begin
    repeat (2) tick(); rst_n = 1'b1; tick();
    // 1. Install two 4K entries inside the same 2M superpage (VPN2=2, VPN1=0, VPN0=1 and VPN0=2)
    upd = '0; upd.valid = 1; upd.v_st_enbl = 1'b1; upd.vpn = {9'd2, 9'd0, 9'd1};
    upd.content.v = 1; upd.content.r = 1; upd.content.a = 1; upd.content.ppn = 44'h80001;
    tick();
    upd.vpn = {9'd2, 9'd0, 9'd2}; upd.content.ppn = 44'h80002;
    tick();
    // 2. Now install a 2M superpage covering VPN2=2, VPN1=0 (is_page=2'b01) -> MUST overwrite one & evict the other!
    upd.vpn = {9'd2, 9'd0, 9'd5}; upd.is_page = 2'b01; upd.content.ppn = 44'h80000;
    tick();
    // 3. Also test duplicate 2M fill from another 4K offset (r129b exact pattern!)
    upd.vpn = {9'd2, 9'd0, 9'd9}; upd.is_page = 2'b01; upd.content.ppn = 44'h80000;
    tick();
    upd.valid = 0;
    // Lookup both 4K offsets -> must hit uniquely (countSetBits(lu_hit)<=1 asserted inside cva6_tlb!)
    lu_acc = 1; lu_va = 64'h0000_0000_8000_1000; tick();
    if (!lu_hit || lu_pte.ppn != 44'h80000) $fatal(1, "FAIL MAIN_TLB_OVL_1");
    lu_va = 64'h0000_0000_8000_2000; tick();
    if (!lu_hit || lu_pte.ppn != 44'h80000) $fatal(1, "FAIL MAIN_TLB_OVL_2");
    $display("PASS tb_main_tlb_ovl");
    $finish;
  end
endmodule
""")

pkgs = [
    core / 'include/config_pkg.sv',
    core / 'include/build_config_pkg.sv',
    core / 'include/cv64a6_imafdc_sv39_config_pkg.sv',
    core / 'include/riscv_pkg.sv',
    core / 'include/ariane_pkg.sv',
    core / 'include/wt_cache_pkg.sv',
    core / 'include/cva6_mmu_pkg.sv',
]

mdir = out / 'sim_main_tlb'
cmd = [
    vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
    '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
    '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
    '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
    f'-I{core / "include"}',
    *[str(p) for p in pkgs if p.exists()],
    str(core / 'cva6_mmu/cva6_tlb.sv'),
    str(tb_sv),
    '--top-module', 'tb_main_tlb_ovl',
    '--Mdir', str(mdir), '-o', 'tb',
]
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
(out / 'build.log').write_text(r.stdout + r.stderr)
if r.returncode != 0:
    print((r.stdout + r.stderr)[-2500:])
    raise RuntimeError(f'build failed rc={r.returncode}')

p = subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)
print('SIM:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_main_tlb_ovl' in p.stdout, 'main tlb sim failed'
print('MAIN_TLB_OVL_REMOTE_PASS')
