#!/usr/bin/env python3
"""Remote Verilator lint + functional unpaired-SC backoff test for main-tree core/cache_subsystem/wt_dcache_missunit.sv."""
import os
import subprocess
from pathlib import Path

data = Path(os.environ['TH_DATA_DIR'])
out = Path(os.environ['TH_OUT_DIR'])
vlt_dir = Path(os.environ.get('HYP8_VERILATOR_DIR', '/opt/testharness/src/verilator-g6lc-clkskip'))
vlt = str(vlt_dir / 'bin/verilator')
env = dict(os.environ, VERILATOR_ROOT=str(vlt_dir), VPATH=str(vlt_dir / 'include'))

core = data / 'main-mu' / 'core'
tp   = data / 'main-mu' / 'tp'

tb_sv = out / 'tb_main_scbackoff.sv'
tb_sv.write_text("""module tb_main_scbackoff;
  import ariane_pkg::*;
  import wt_cache_pkg::*;
  localparam config_pkg::cva6_cfg_t C = build_config_pkg::build_config(cva6_config_pkg::cva6_cfg);

  typedef struct packed {
    logic                                  vld;
    logic                                  all;
    logic [C.DCACHE_INDEX_WIDTH-1:0]       idx;
    logic [C.DCACHE_SET_ASSOC_WIDTH-1:0]   way;
  } dcache_inval_t;
  typedef struct packed {
    logic [2:0]                            data_prot;
    wt_cache_pkg::dcache_out_t             rtype;
    logic [2:0]                            size;
    logic [C.DCACHE_SET_ASSOC_WIDTH-1:0]   way;
    logic [C.PLEN-1:0]                     paddr;
    logic [C.XLEN-1:0]                     data;
    logic [C.DCACHE_USER_WIDTH-1:0]        user;
    logic                                  nc;
    logic [C.MEM_TID_WIDTH-1:0]            tid;
    ariane_pkg::amo_t                      amo_op;
  } dcache_req_t;
  typedef struct packed {
    wt_cache_pkg::dcache_in_t              rtype;
    logic [C.DCACHE_LINE_WIDTH-1:0]        data;
    logic [C.DCACHE_USER_LINE_WIDTH-1:0]   user;
    dcache_inval_t                         inv;
    logic [C.MEM_TID_WIDTH-1:0]            tid;
  } dcache_rtrn_t;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  task tick(); @(posedge clk); #1; endtask

  amo_req_t  amo_req  = '0;
  amo_resp_t amo_resp;
  dcache_req_t  mem_req;
  logic         mem_ack = 0, mem_rtrn_vld = 0;
  dcache_rtrn_t mem_rtrn = '0;
  logic [2:0]   miss_req = '0, miss_we = '0, miss_nc = '0;
  logic [2:0][C.XLEN-1:0] miss_wdata = '0;
  logic [2:0][C.PLEN-1:0] miss_paddr = '0;
  logic [2:0][2:0]        miss_size  = '0;
  logic [2:0][C.DcacheIdWidth-1:0] miss_id = '0;
  logic [2:0][2:0]        miss_prot  = '0;
  logic                   flush_ack, mem_data_req;

  wt_dcache_missunit #(
    .CVA6Cfg(C),
    .DCACHE_CL_IDX_WIDTH(C.DCACHE_INDEX_WIDTH - C.DCACHE_OFFSET_WIDTH),
    .AmoTxId(4'd3), .NumPorts(3),
    .dcache_req_t(dcache_req_t), .dcache_rtrn_t(dcache_rtrn_t)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .enable_i(1'b1), .flush_i(1'b0), .flush_ack_o(flush_ack), .miss_o(), .cache_en_o(),
    .wbuffer_empty_i(1'b1), .mbe_i(1'b0),
    .amo_req_i(amo_req), .amo_resp_o(amo_resp),
    .miss_req_i(miss_req), .miss_ack_o(), .miss_nc_i(miss_nc), .miss_we_i(miss_we),
    .miss_wdata_i(miss_wdata), .miss_wuser_i('0), .miss_paddr_i(miss_paddr),
    .miss_vld_bits_i('0), .miss_size_i(miss_size),
    .miss_id_i(miss_id), .miss_prot_i(miss_prot),
    .miss_replay_o(), .miss_rtrn_vld_o(), .miss_rtrn_id_o(),
    .tx_paddr_i('0), .tx_vld_i('0),
    .wr_cl_vld_o(), .wr_cl_nc_o(), .wr_cl_we_o(), .wr_cl_tag_o(), .wr_cl_idx_o(),
    .wr_cl_off_o(), .wr_cl_data_o(), .wr_cl_user_o(), .wr_cl_data_be_o(), .wr_vld_bits_o(),
    .mem_rtrn_vld_i(mem_rtrn_vld), .mem_rtrn_i(mem_rtrn),
    .mem_data_req_o(mem_data_req), .mem_data_ack_i(mem_ack), .mem_data_o(mem_req)
  );

  task automatic run_amo(input amo_t op, input logic [63:0] res);
    bit sent = 0;
    amo_req = '{req: 1'b1, amo_op: op, size: 2'b11, operand_a: 64'h8000_1000, operand_b: 64'h1, default: '0};
    mem_ack = 1'b1;
    repeat (6) begin
      #1;
      if (mem_data_req && mem_req.rtype == DCACHE_ATOMIC_REQ) begin
        sent = 1;
        tick();
        break;
      end
      tick();
    end
    if (!sent) $fatal(1, "FAIL AMO_NOT_ACCEPTED op=%0d bo=%b", op, dut.sc_backoff_over);
    mem_ack = 1'b0;
    mem_rtrn_vld = 1'b1;
    mem_rtrn = '{rtype: DCACHE_ATOMIC_ACK, data: {64'd0, res}, default: '0};
    #1;
    if (!amo_resp.ack) $fatal(1, "FAIL AMO_NO_ACK op=%0d", op);
    tick();
    mem_rtrn_vld = 1'b0;
    amo_req = '0;
    tick();
  endtask

  initial begin
    repeat (3) tick();
    rst_n = 1'b1;
    // wait for initial FLUSH -> IDLE (cache_en_o rises when out of FLUSH)
    repeat (600) begin
      tick();
      if (dut.cache_en_o) break;
    end
    if (!dut.cache_en_o) $fatal(1, "FAIL NOT_IDLE");

    // 1. 12 consecutive UNPAIRED failing SCs (trap-entry reservation clears)
    //    must NEVER arm exp_backoff (sc_backoff_over stays 1)!
    for (int k = 0; k < 12; k++) begin
      run_amo(AMO_SC, 64'd1);
      if (!dut.sc_backoff_over) $fatal(1, "FAIL UNPAIRED_SC_BACKOFF k=%0d", k);
    end

    // 2. Paired LR followed by failing SC MUST set & consume lr_pending_q
    run_amo(AMO_LR, 64'h55);
    if (!dut.lr_pending_q) $fatal(1, "FAIL LR_PENDING_NOT_SET");
    run_amo(AMO_SC, 64'd1);
    if (dut.lr_pending_q) $fatal(1, "FAIL LR_PENDING_NOT_CLEARED");

    // 3. Passing SC clears backoff
    run_amo(AMO_SC, 64'd0);
    if (!dut.sc_backoff_over) $fatal(1, "FAIL SC_PASS_NO_CLEAR");

    $display("PASS tb_main_scbackoff");
    $finish;
  end
endmodule
""")

srcs = [
    tp / 'common_cells/src/cf_math_pkg.sv',
    tp / 'common_cells/src/lzc.sv',
    tp / 'common_cells/src/lfsr.sv',
    tp / 'common_cells/src/rr_arb_tree.sv',
    tp / 'common_cells/src/exp_backoff.sv',
    core / 'include/config_pkg.sv',
    core / 'include/build_config_pkg.sv',
    core / 'include/g6lc64_smt2_config_pkg.sv',
    core / 'include/riscv_pkg.sv',
    core / 'include/ariane_pkg.sv',
    core / 'include/wt_cache_pkg.sv',
    core / 'cache_subsystem/wt_dcache_missunit.sv',
    tb_sv,
]

mdir = out / 'sim'
cmd = [
    vlt, '--cc', '--main', '--exe', '--build', '-j', '2', '--timing', '--assert',
    '-Wno-fatal', '-Wno-TIMESCALEMOD', '-Wno-UNUSED', '-Wno-WIDTHTRUNC',
    '-Wno-WIDTHEXPAND', '-Wno-PINCONNECTEMPTY', '-Wno-CASEINCOMPLETE',
    '-Wno-UNOPTFLAT', '-Wno-DECLFILENAME', '-Werror-LATCH',
    f'-I{core / "include"}', f'-I{tp / "common_cells/include"}',
    *[str(s) for s in srcs],
    '--top-module', 'tb_main_scbackoff',
    '--Mdir', str(mdir), '-o', 'tb',
]
r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=180)
(out / 'build.log').write_text(r.stdout + r.stderr)
if r.returncode != 0:
    print((r.stdout + r.stderr)[-2500:])
    raise RuntimeError(f'build failed rc={r.returncode}')

p = subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)
print('SIM:', (p.stdout + p.stderr).strip())
assert p.returncode == 0 and 'PASS tb_main_scbackoff' in p.stdout, 'sim failed'
print('MAIN_SCBACKOFF_REMOTE_PASS')
