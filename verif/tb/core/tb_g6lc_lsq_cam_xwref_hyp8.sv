// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Isolated hyp8 g6lc_lsq_cam_bank regression for the Zicclsm cross-word
// equivalence reference. An older doubleword at byte offset 5 crosses into
// the next aligned doubleword; a younger aligned doubleword event in that
// next word must match through the production cross_hit term. Before the
// reference model learned the same term this exact shape tripped the
// simulation-only `equiv cambe` assertion even though production behavior
// was the intended conservative hazard report.
//
// PASS token: PASS tb_g6lc_lsq_cam_xwref_hyp8
module tb_g6lc_lsq_cam_xwref_hyp8;
  import g6lc_core_pkg::*;
  localparam config_pkg::g6lc_cfg_t C =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
  localparam int unsigned IDW = C.TRANS_ID_BITS;
  localparam int unsigned HIDW = $clog2(C.NrHarts > 1 ? C.NrHarts : 2);
  localparam int unsigned LANES = (C.XLEN + 7) / 8;

  typedef struct packed {
    logic                    valid;
    logic                    addr_v;
    logic                    data_v;
    logic [HIDW-1:0]         hart;
    logic [C.PLEN-1:0]       addr;
    logic [1:0]              size;
    logic [LANES-1:0]        be;
  } cam_ent_t;

  logic clk = 0, rst_n = 0, flush = 0;
  always #5 clk = ~clk;
  task tick(); @(posedge clk); #1; endtask

  function automatic logic [LANES-1:0] lane_be(
      input logic [C.PLEN-1:0] a,
      input logic [1:0]        size
  );
    automatic logic [LANES-1:0] m;
    m = '0;
    for (int unsigned b = 0; b < LANES; b++)
      if (b < (1 << size)) m[b] = 1'b1;
    return m << a[2:0];
  endfunction

  logic [C.NR_SB_ENTRIES-1:0] cancelled = '0;
  logic                       ev_valid = 0;
  logic [IDW-1:0]             ev_id = '0;
  logic [C.PLEN-1:0]          ev_addr = '0;
  logic [1:0]                 ev_size = '0;
  logic [LANES-1:0]           ev_be = '0;
  logic [HIDW-1:0]            ev_hart = '0;
  cam_ent_t [0:0]             ent;
  logic [0:0]                 match, unres, nodata;

  g6lc_lsq_cam_bank #(
      .G6LCCfg (C),
      .ENTRIES (1),
      .cam_ent_t(cam_ent_t)
  ) dut (
      .clk_i           (clk),
      .rst_ni          (rst_n),
      .flush_i         (flush),
      .cancelled_mask_i(cancelled),
      .ev_valid_i      (ev_valid),
      .ev_id_i         (ev_id),
      .ev_addr_i       (ev_addr),
      .ev_size_i       (ev_size),
      .ev_be_i         (ev_be),
      .ev_hart_i       (ev_hart),
      .ent_i           (ent),
      .match_o         (match),
      .unres_o         (unres),
      .nodata_o        (nodata)
  );

  initial begin
    ent[0] = '0;
    repeat (3) tick();
    rst_n = 1'b1;
    tick();

    // Older SD at 0x1005 covers bytes 5..12.  Its low-word footprint is
    // bytes 5..7; the cross-word continuation enters the next aligned word.
    ent[0].valid  = 1'b1;
    ent[0].addr_v = 1'b1;
    ent[0].data_v = 1'b1;
    ent[0].hart   = '0;
    ent[0].addr   = C.PLEN'(64'h1005);
    ent[0].size   = 2'd3;
    ent[0].be     = lane_be(C.PLEN'(64'h1005), 2'd3);

    // Younger aligned LD event at 0x1008 covers bytes 8..15. Same-word lane
    // overlap is false; only the Zicclsm adjacent-word cross_hit term matches.
    ev_valid = 1'b1;
    ev_id    = IDW'(2);
    ev_addr  = C.PLEN'(64'h1008);
    ev_size  = 2'd3;
    ev_be    = lane_be(C.PLEN'(64'h1008), 2'd3);
    ev_hart  = '0;
    tick();
    ev_valid = 1'b0;

    if (!match[0]) begin
      $display("FAIL XW_CAM_MATCH");
      $fatal(1, "tb_g6lc_lsq_cam_xwref_hyp8");
    end

    // One more clock makes the registered output and reference-model
    // assertion compare the same nonzero cross-word verdict.
    tick();
    $display("PASS tb_g6lc_lsq_cam_xwref_hyp8");
    $finish;
  end
endmodule
