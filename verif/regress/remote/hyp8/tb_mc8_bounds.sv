// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_mc8_bounds;
  import g6lc_l2_tb_pkg::*;
  logic clk = 0, rst_n = 0;
  logic [7:0] push, token;
  logic [7:0][7:0] tokens;
  logic [6:0] idx;
  logic valid, lookup, alloc;
  always #5 clk = ~clk;

  logic launch_pf = 0, use_pf = 0, install_pf = 0;
  logic [3:0] probe_idx = 3;
  logic pf_row, pf_hit, pf_marked;
  g6lc_l2_tag #(
    .NUM_SETS(16), .SET_ASSOC(8), .TAG_WIDTH(8), .IDX_WIDTH(4),
    .TAG_SRAM(1), .PF_TAG(1)
  ) tags (
    .clk_i(clk), .rst_ni(rst_n), .launch_i(launch_pf), .launch_index_i(4'd4),
    .lookup_i(use_pf), .index_i(probe_idx), .tag_i(8'had), .probe_way_i('0),
    .row_valid_o(pf_row), .hit_o(pf_hit), .hit_pf_o(pf_marked),
    .write_i(install_pf), .write_index_i(4'd4), .write_way_i(3'd2),
    .write_tag_i(8'had), .write_valid_i(1'b1), .write_pf_i(1'b1),
    .pf_consume_i('0), .inval_i('0), .inval_index_i('0), .inval_way_i('0),
    .inval_match_i('0), .inval_match_index_i('0), .inval_match_tag_i('0),
    .inval_set_i('0), .inval_set_index_i('0)
  );

  g6lc_bp_ckpt #(.DEPTH(128), .NR_PUSH(8), .TOK_W(8)) bp (
    .clk_i(clk), .rst_ni(rst_n), .flush_i('0), .clear_i('0),
    .push_hart_i('0), .pop_hart_i('0), .push_i(push), .push_tok_i(tokens),
    .push_ghist_i('0), .push_ras_tos_i('0), .push_ras_cnt_i('0), .push_ras_top_i('0),
    .alloc_v_o(alloc), .pop_i('0), .pop_v_i(lookup), .pop_idx_i(idx),
    .restore_i('0), .entry_valid_o(valid), .entry_tok_o(token)
  );

  g6lc_l2_top #(
    .Enable(1), .BYTE_SIZE(8192), .SET_ASSOC(8), .LINE_WIDTH(512),
    .MSHR_DEPTH(16), .PF_EN(1), .AXI_ADDR_WIDTH(AW), .AXI_DATA_WIDTH(DW),
    .AXI_ID_WIDTH(IDW), .AXI_USER_WIDTH(UW), .axi_req_t(req_t), .axi_resp_t(resp_t)
  ) cache (
    .clk_i(clk), .rst_ni(rst_n), .slv_req_i('0), .mst_resp_i('0),
    .l2_quiesce_i('0), .l2_back_inval_valid_i('0), .l2_back_inval_addr_i('0),
    .l2_block_slv_i('0), .l2_inval_all_i('0), .l2_evict_ready_i('1)
  );

  initial begin
    g6lc_hyp_pkg::g6lc_hyp_cfg_t unsafe_cfg;
    if (!g6lc_hyp_pkg::hyp_cfg_ok(g6lc_hyp_pkg::Hyp8) ||
        !g6lc_hyp_pkg::hyp_cfg_ok(g6lc_hyp_pkg::Hyp8Deep))
      $fatal(1, "production wake profiles must remain legal");
    unsafe_cfg = g6lc_hyp_pkg::Hyp8;
    unsafe_cfg.IqGrantWake = 1'b1;
    if (g6lc_hyp_pkg::hyp_cfg_ok(unsafe_cfg))
      $fatal(1, "grant wake without a producer stall replay is unsafe");
    $display("PASS wake profile legality");
    push = 0;
    lookup = 0;
    idx = 0;
    @(negedge clk);
    rst_n = 1;
    // Launch PF set 4, then leave the demand index on 3 while PF is idle.
    install_pf = 1;
    launch_pf = 1;
    @(negedge clk);
    install_pf = 0;
    if (!pf_row || pf_hit || pf_marked) $fatal(1, "unused PF row produced hit");
    use_pf = $test$plusargs("wrong_row");
    @(negedge clk);
    launch_pf = 0;
    probe_idx = 4;
    use_pf = 1;
    #1;
    if (!pf_row || !pf_hit || !pf_marked) $fatal(1, "PF relaunch lost tag");
    @(negedge clk);
    use_pf = 0;
    $display("PASS unused and relaunched PF rows");
    for (int base = 0; base < 128; base += 8) begin
      push = '1;
      for (int k = 0; k < 8; k++) tokens[k] = 8'(base + k + 1);
      #1;
      if (!alloc) $fatal(1, "allocation refused at %0d", base);
      @(negedge clk);
    end
    push = 0;
    lookup = 1;
    for (int i = 0; i < 128; i++) begin
      idx = 7'(i);
      @(negedge clk);
      if (!valid || token !== 8'(i + 1)) $fatal(1, "checkpoint %0d token=%0d", i, token);
    end
    lookup = 0;
    $display("PASS 128 checkpoint tokens");

    // Isolate the allocation edge, not the replacement policy or AXI protocol.
    // Reset between forced allocations so no fictitious fill can advance.
    for (int i = 0; i < 32; i++) begin
      rst_n = 0;
      @(negedge clk);
      force cache.gen_l2.ev_fifo_push = 1;
      force cache.gen_l2.mshr_alloc_idx = 4'(i);
      force cache.gen_l2.alloc_is_pf_state = i[4];
      force cache.gen_l2.victim_way_w = 3'd5;
      force cache.gen_l2.pf_way_w = 3'd6;
      rst_n = 1;
      @(negedge clk);
      if (cache.gen_l2.fill_way_q[i[3:0]] !== (i[4] ? 3'd6 : 3'd5))
        $fatal(1, "fill slot %0d prefetch=%b", i[3:0], i[4]);
      release cache.gen_l2.ev_fifo_push;
      release cache.gen_l2.mshr_alloc_idx;
      release cache.gen_l2.alloc_is_pf_state;
      release cache.gen_l2.victim_way_w;
      release cache.gen_l2.pf_way_w;
    end
    $display("PASS 16 demand and 16 prefetch fill ways");
    $finish;
  end
endmodule
