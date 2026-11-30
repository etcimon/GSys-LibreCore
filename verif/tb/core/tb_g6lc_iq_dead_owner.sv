// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Etienne Cimon
//
// Isolated leaf TB for the hyp8 banked IQ dead-owner kill contract.
//
// A scoreboard cancellation bit is transient across the commit-drop edge:
// once the dead owner is reclaimed, cancelled_mask no longer names its tid.
// The IQ must therefore treat loss of sb_live as the same kill evidence. This
// bench inserts a live ACCEL op away from the commit head, then drops only
// its sb_live bit and moves the raw commit pointer to it. The entry must stay
// invisible. A following live head op is the positive control that the queue
// itself is still functional.
module tb_g6lc_iq_dead_owner;
  import g6lc_core_pkg::*;
  parameter int NP = 2, DEPTH = 8;
  localparam int HELD_CYCLES = 70, ISSUE_TIMEOUT = 140;
  function automatic config_pkg::g6lc_cfg_t configuration();
    config_pkg::g6lc_cfg_t c = config_pkg::g6lc_cfg_empty;
    c.NrIssuePorts = NP; c.NrWbPorts = 2; c.NR_SB_ENTRIES = 16; c.TRANS_ID_BITS = 4;
    c.RVV = 1; c.EnableAccelerator = 1;
    return c;
  endfunction
  localparam config_pkg::g6lc_cfg_t C = configuration();
  typedef struct packed {
    fu_t fu; fu_op op; logic [3:0] trans_id; logic hart_id; logic [31:0] pc;
    logic [4:0] rd; logic [4:0] rs1; logic [4:0] rs2; logic [7:0] p_frd;
  } sbe_t;
  logic clk = 0, rst_n = 0, flush = 0, mem_stall = 0, full, empty;
  logic [15:0] cancel = '0, st_unresolved = '0, st_live = '0;
  logic [15:0] sb_live = '1;
  logic [3:0] commit_ptr = '0;
  logic [NP-1:0] dv = '0, da, iv, ia = '0, r1 = '0, r2 = '0, bypass = '0;
  sbe_t [NP-1:0] ds, is;
  logic [NP-1:0][31:0] di, ii;
  logic [NP-1:0][3:0] p1, p2, pd, ip;
  int checked = 0;

  g6lc_iq #(.G6LCCfg(C), .DEPTH(DEPTH), .PRF_W(4), .scoreboard_entry_t(sbe_t)) dut (
    .clk_i(clk), .rst_ni(rst_n), .flush_i(flush), .cancelled_mask_i(cancel),
    .disp_valid_i(dv), .disp_sbe_i(ds), .disp_orig_i(di), .disp_prs1_i(p1), .disp_prs2_i(p2), .disp_prd_i(pd),
    .disp_fprs1_i('0), .disp_fprs2_i('0), .disp_fprs3_i('0),
    .disp_fpr_rs1_i('0), .disp_fpr_rs2_i('0), .disp_fpr_rs3_i('0),
    .disp_rs3_ready_i('1), .fwb_valid_i('0), .fwb_prd_i('0),
    .disp_rs1_ready_i(r1), .disp_rs2_ready_i(r2), .disp_may_bypass_i(bypass), .disp_ack_o(da), .full_o(full), .empty_o(empty),
    .wb_valid_i('0), .wb_prd_i('0),
    .lsu_ready_i(1'b1), .fpu_ready_i(1'b1), .csr_ready_i(1'b1), .mult_ready_i(1'b1),
    .steer_hint_i('0), .steer_pre_valid_i('0), .steer_pre_hint_i('0),
    .replay_valid_i(1'b0), .replay_tid_i('0),
    .issue_sbe_o(is), .issue_orig_o(ii), .issue_prd_o(ip), .issue_valid_o(iv), .issue_ack_i(ia), .mem_stall_i(mem_stall),
    .st_live_mask_i(st_live), .st_unresolved_mask_i(st_unresolved), .st_hart_mask_i(st_live),
    .commit_ptr_i(commit_ptr), .sb_live_i(sb_live));

  task automatic tick; clk = 1; #2; clk = 0; #2; endtask
  task automatic clear_inputs;
    flush = 0; mem_stall = 0; cancel = '0; dv = '0; ds = '0; di = '0;
    p1 = '0; p2 = '0; pd = '0; r1 = '0; r2 = '0; bypass = '0;
  endtask
  task automatic offer_op(input int id, input fu_t fu, input fu_op op);
    dv[0] = 1; ds[0] = '{fu: fu, op: op, trans_id: 4'(id), hart_id: 1'b0,
                    pc: 32'h1000 + 32'(id) * 4, rd: '0, rs1: '0, rs2: '0, p_frd: '0};
    di[0] = 32'h13000000 + 32'(id); p1[0] = 0; p2[0] = 0; pd[0] = 4'(id);
    r1[0] = 1; r2[0] = 1; bypass[0] = 0;
    tick(); clear_inputs(); #2;
  endtask
  task automatic expect_held(input string tag);
    repeat (HELD_CYCLES) begin
      if (iv !== '0) $fatal(1, "%s iv=%b expected held", tag, iv);
      tick();
    end
    checked++;
  endtask
  task automatic expect_issue(input int id, input string tag);
    int n = 0;
    while (iv === '0 && n < ISSUE_TIMEOUT) begin tick(); n++; end
    if (iv === '0) $fatal(1, "%s iv never rose", tag);
    if (!(iv[0] && is[0].trans_id === 4'(id)))
      $fatal(1, "%s wrong issue iv=%b tid0=%0d want=%0d", tag, iv, is[0].trans_id, id);
    checked++;
  endtask

  initial begin
    clear_inputs(); #2; tick(); rst_n = 1; #2;

    // Owner dies after the IQ insertion while its raw tid is still behind the
    // commit head. When the head later reaches 9, neither the transient
    // cancellation mask nor a live scoreboard slot can save the entry.
    commit_ptr = 4'd0;
    offer_op(9, ACCEL, ACCEL_OP);
    repeat (10) tick();
    sb_live[9] = 1'b0;
    commit_ptr = 4'd9;
    expect_held("IQ_DEAD_OWNER_HELD");

    // Positive control: a new live head-only owner still issues on port 0.
    offer_op(10, ACCEL, ACCEL_OP);
    commit_ptr = 4'd10;
    expect_issue(10, "IQ_DEAD_OWNER_LIVE_CONTROL");
    ia[0] = 1'b1; tick(); ia = '0; #2;

    // Pipeline/presentation kill: a head-live op is allowed all the way to
    // the registered issue presentation, then its owner dies before ack.
    // The persistent dead-owner term must retract the presentation even
    // though the transient cancelled mask never pulses.
    commit_ptr = 4'd11;
    offer_op(11, ACCEL, ACCEL_OP);
    expect_issue(11, "IQ_DEAD_OWNER_PRESENT");
    sb_live[11] = 1'b0;
    #1;
    if (iv !== '0) $fatal(1, "IQ_DEAD_OWNER_RETRACT iv=%b", iv);
    ia[0] = 1'b1; tick(); ia = '0; #1;
    if (iv !== '0) $fatal(1, "IQ_DEAD_OWNER_ACK iv=%b", iv);
    checked++;

    $display("PASS tb_g6lc_iq_dead_owner checked=%0d", checked);
    $finish;
  end
endmodule
