#!/usr/bin/env python3
"""Remote Verilator test for main-tree core/cva6_mmu/cva6_mmu.sv r100 ptw_walk_is_fetch (positive + G6LC_MUT_MMU_PTW_FOREIGN)."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

core = data / 'main-core-lint' / 'core'
tp   = data / 'main-core-lint' / 'tp'

tb_sv = out / 'tb_main_mmu_r100.sv'
tb_sv.write_text("""`include "g6lc_core_types.svh"
module tb_main_mmu_r100;
  import ariane_pkg::*;
  localparam config_pkg::cva6_cfg_t C = build_config_pkg::build_config(cva6_config_pkg::cva6_cfg);

  typedef `G6LC_EXCEPTION_T(C) exception_t;
  typedef struct packed {
    logic                    fetch_valid;
    logic [C.PLEN-1:0]       fetch_paddr;
    exception_t              fetch_exception;
  } icache_areq_t;
  typedef struct packed {
    logic                    fetch_req;
    logic [C.VLEN-1:0]       fetch_vaddr;
  } icache_arsp_t;
  typedef struct packed {
    logic [C.DCACHE_INDEX_WIDTH-1:0] address_index;
    logic [C.DCACHE_TAG_WIDTH-1:0]   address_tag;
    logic [C.XLEN-1:0]               data_wdata;
    logic [C.DCACHE_USER_WIDTH-1:0]  data_wuser;
    logic                            data_req;
    logic                            data_we;
    logic [(C.XLEN/8)-1:0]           data_be;
    logic [1:0]                      data_size;
    logic [C.DcacheIdWidth-1:0]      data_id;
    logic                            kill_req;
    logic                            tag_valid;
    logic [7:0]                      cbo_op;
    logic [2:0]                      data_prot;
  } dcache_req_i_t;
  typedef struct packed {
    logic                            data_gnt;
    logic                            data_rvalid;
    logic [C.DcacheIdWidth-1:0]      data_rid;
    logic [C.XLEN-1:0]               data_rdata;
    logic [C.DCACHE_USER_WIDTH-1:0]  data_ruser;
  } dcache_req_o_t;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  task tick(); @(posedge clk); #1; endtask

  icache_arsp_t  fet_in  = '0;
  icache_areq_t  fet_out;
  dcache_req_i_t ptw_req;
  dcache_req_o_t ptw_rsp = '0;
  riscv::pmpcfg_t [C.NrPMPEntries-1:0] pmpcfg = '{default: '0};
  logic [C.NrPMPEntries-1:0][C.PLEN-3:0] pmpaddr = '{default: '0};

  // 2-cycle PTW memory responder: always returns invalid PTE=0 (forces ptw_error!)
  logic ptw_d1 = 0, ptw_d2 = 0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ptw_d1 <= 0; ptw_d2 <= 0;
    end else begin
      ptw_d1 <= ptw_req.data_req && ptw_rsp.data_gnt;
      ptw_d2 <= ptw_d1;
    end
  end
  always_comb begin
    ptw_rsp = '0;
    ptw_rsp.data_gnt    = 1'b1;
    ptw_rsp.data_rvalid = ptw_d2;
    ptw_rsp.data_rdata  = 64'd0;  // invalid PTE (v=0) -> ptw_error!
  end

  cva6_mmu #(
    .CVA6Cfg(C),
    .icache_areq_t(icache_areq_t), .icache_arsp_t(icache_arsp_t),
    .dcache_req_i_t(dcache_req_i_t), .dcache_req_o_t(dcache_req_o_t),
    .exception_t(exception_t)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .flush_i(1'b0),
    .enable_translation_i(1'b1), .enable_g_translation_i(1'b0),
    .en_ld_st_translation_i(1'b0), .en_ld_st_g_translation_i(1'b0),
    .icache_areq_i(fet_in), .icache_areq_o(fet_out),
    .misaligned_ex_i('0), .lsu_req_i(1'b0), .lsu_vaddr_i('0), .lsu_tinst_i('0),
    .lsu_is_store_i(1'b0), .csr_hs_ld_st_inst_o(), .lsu_dtlb_hit_o(), .lsu_dtlb_ppn_o(),
    .lsu_valid_o(), .lsu_paddr_o(), .lsu_exception_o(), .lsu_exception_ptw_o(),
    .priv_lvl_i(riscv::PRIV_LVL_S), .v_i(1'b0),
    .ld_st_priv_lvl_i(riscv::PRIV_LVL_S), .ld_st_v_i(1'b0),
    .sum_i(1'b0), .vs_sum_i(1'b0), .mxr_i(1'b0), .vmxr_i(1'b0),
    .hlvx_inst_i(1'b0), .hs_ld_st_inst_i(1'b0),
    .flush_tlb_i(1'b0), .flush_tlb_vvma_i(1'b0), .flush_tlb_gvma_i(1'b0),
    .asid_to_be_flushed_i('0), .vmid_to_be_flushed_i('0),
    .vaddr_to_be_flushed_i('0), .gpaddr_to_be_flushed_i('0),
    .asid_i('0), .fet_asid_i('0), .vs_asid_i('0), .fet_vs_asid_i('0),
    .vmid_i('0), .fet_vmid_i('0),
    .fetch_hart_i('0), .lsu_hart_i('0),
    .satp_ppn_i(C.PPNW'(44'h80000)), .fet_satp_ppn_i(C.PPNW'(44'h80000)),
    .vsatp_ppn_i('0), .fet_vsatp_ppn_i('0), .hgatp_ppn_i('0), .fet_hgatp_ppn_i('0),
    .fet_mxr_i(1'b0), .fet_vmxr_i(1'b0), .fet_mbe_i(1'b0),
    .shared_tlb_flush_busy_o(),
    .req_port_i(ptw_rsp), .req_port_o(ptw_req),
    .pmpcfg_i(pmpcfg), .pmpaddr_i(pmpaddr),
    .fet_pmpcfg_i(pmpcfg), .fet_pmpaddr_i(pmpaddr),
    .itlb_miss_o(), .dtlb_miss_o(), .mbe_i(1'b0)
  );

  initial begin
    pmpcfg[0]  = '{locked: 1'b0, reserved: 2'b0, addr_mode: riscv::NAPOT,
                   access_type: '{x: 1'b1, w: 1'b1, r: 1'b1}};
    pmpaddr[0] = '1;
    repeat (3) tick();
    rst_n = 1'b1;
    tick();

    // 1. Start a fetch walk for stale M-mode window 0x0000_0000_8000_04f0
    fet_in = '{fetch_req: 1'b1, fetch_vaddr: 64'h0000_0000_8000_04f0};
    tick();
    // Immediately redirect fetch to real mret target 0xffff_ffff_8000_6e88
    // while the stale 0x8000_04f0 walk is still in flight and about to error!
    fet_in = '{fetch_req: 1'b1, fetch_vaddr: 64'hFFFF_FFFF_8000_6E88};
    // Monitor until the stale 0x8000_04f0 walk completes: it MUST NOT fault 0xffffffff80006e88!
    for (int c = 0; c < 8; c++) begin
      #1;
      if (fet_out.fetch_valid && fet_out.fetch_exception.valid &&
          fet_out.fetch_exception.tval == 64'h0000_0000_8000_04f0) begin
        $display("FAIL MAIN_MMU_FOREIGN_WALK_DROPPED tval=%h", fet_out.fetch_exception.tval);
        $fatal(1, "foreign walk faulted target fetch");
      end
      tick();
    end

    // 2. Now wait for 0xffffffff80006e88's OWN walk to fault -> MUST deliver exact tval!
    begin
      bit own_fault = 0;
      for (int c = 0; c < 15; c++) begin
        #1;
        if (fet_out.fetch_valid && fet_out.fetch_exception.valid &&
            fet_out.fetch_exception.cause == riscv::INSTR_PAGE_FAULT &&
            fet_out.fetch_exception.tval == 64'hFFFF_FFFF_8000_6E88) begin
          own_fault = 1;
          break;
        end
        tick();
      end
      if (!own_fault) $fatal(1, "FAIL MAIN_MMU_OWN_WALK_FAULT");
    end

    $display("PASS tb_main_mmu_r100");
    $finish;
  end
endmodule
""")

srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    tp / 'common_cells/src/lzc.sv',
    tp / 'common_cells/src/lfsr.sv',
    core / 'include/config_pkg.sv',
    core / 'include/build_config_pkg.sv',
    core / 'include/cv64a6_imafdc_sv39_config_pkg.sv',
    core / 'include/riscv_pkg.sv',
    core / 'include/ariane_pkg.sv',
    core / 'include/wt_cache_pkg.sv',
    core / 'include/cva6_mmu_pkg.sv',
    core / 'pmp/src/pmp_entry.sv',
    core / 'pmp/src/pmp.sv',
    core / 'cva6_mmu/cva6_tlb.sv',
    core / 'cva6_mmu/cva6_shared_tlb.sv',
    core / 'cva6_mmu/cva6_ptw.sv',
    core / 'cva6_mmu/cva6_mmu.sv',
    tb_sv,
]

def run_case(name, extra=()):
    mdir = out / name
    cmd = [
        vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
        '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
        '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
        '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
        f'-I{core / "include"}',
        *[str(s) for s in srcs if s.exists()],
        '--top-module', 'tb_main_mmu_r100',
        '--Mdir', str(mdir), '-o', 'tb', *extra,
    ]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
    if r.returncode != 0:
        print((r.stdout + r.stderr)[-2500:])
        raise RuntimeError(f'build {name} failed rc={r.returncode}')
    return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)

p = run_case('pos')
print('POS:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_main_mmu_r100' in p.stdout, 'positive failed'

m = run_case('mut', ['-DG6LC_MUT_MMU_PTW_FOREIGN'])
print('MUT:', (m.stdout + m.stderr).strip()[:300])
assert m.returncode != 0 and 'FAIL MAIN_MMU_FOREIGN_WALK_DROPPED' in (m.stdout + m.stderr), 'mutation not caught'

print('MAIN_MMU_R100_REMOTE_PASS')
