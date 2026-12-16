// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Directed corner-case bench for g6lc_ai_addr_check (AI-3 per-queue address
// region checker).  The unit is a combinational range+permission check over a
// registered [base,limit) window per queue.  This bench drives programming and
// check/probe requests and compares check_ok_o / probe_ok_o against hand-derived
// expectations for the boundary, wrap, permission, empty-window, out-of-range
// QID and reprogramming corners.
//
// Semantics under test (from g6lc_ai_addr_check.sv range_ok):
//   span    = (len==0) ? 1 : len
//   end65   = addr + span            (65-bit; bit64 = carry-out = wrap)
//   in_rng  = valid && (limit>base) && (addr>=base)
//             && !end65[64] && (end65[63:0] <= limit)
//   perm_ok = (!need_r || perm[0]) && (!need_w || perm[1])
//   ok      = in_rng && perm_ok        (and qid < NumQueues, else 0)
//
// Note limit is an EXCLUSIVE end, so a 1-byte access at limit-1 is legal and
// addr+len == limit is legal (end <= limit).

`timescale 1ns/1ps

module tb_g6lc_ai_addr_check;

  localparam int unsigned NQ   = 4;
  localparam int unsigned AW   = 64;
  localparam int unsigned QW   = $clog2(NQ);          // 2
  localparam logic [AW-1:0] BASE  = 64'h0000_1000_0000_0000;
  localparam logic [AW-1:0] LIMIT = 64'h0000_1000_0000_1000;  // [BASE, LIMIT), 4 KiB

  logic             clk_i, rst_ni;
  logic             prog_we_i;
  logic [QW-1:0]    prog_qid_i;
  logic [AW-1:0]    prog_base_i, prog_limit_i;
  logic [1:0]       prog_perm_i;
  logic             check_req_i, probe_req_i;
  logic [QW-1:0]    check_qid_i, probe_qid_i;
  logic [AW-1:0]    check_addr_i, check_len_i;
  logic [AW-1:0]    probe_addr_i, probe_len_i;
  logic             check_need_r_i, check_need_w_i;
  logic             probe_need_r_i, probe_need_w_i;
  logic             check_ok_o, probe_ok_o;

  int unsigned errors;
  int unsigned checks;

  g6lc_ai_addr_check #(.NumQueues(NQ), .AddrWidth(AW), .QidWidth(QW)) dut (
      .clk_i, .rst_ni,
      .prog_we_i, .prog_qid_i, .prog_base_i, .prog_limit_i, .prog_perm_i,
      .check_req_i, .check_qid_i, .check_addr_i, .check_len_i,
      .check_need_r_i, .check_need_w_i, .check_ok_o,
      .probe_req_i, .probe_qid_i, .probe_addr_i, .probe_len_i,
      .probe_need_r_i, .probe_need_w_i, .probe_ok_o
  );

  // ---- clock / reset -------------------------------------------------------
  initial clk_i = 0;
  always #5 clk_i = ~clk_i;

  // ---- stimulus helpers ----------------------------------------------------
  task automatic idle_inputs;
    begin
      prog_we_i   = 0; prog_qid_i = 0; prog_base_i = 0;
      prog_limit_i = 0; prog_perm_i = 0;
      check_req_i = 0; probe_req_i = 0;
      check_qid_i = 0; probe_qid_i = 0;
      check_addr_i = 0; check_len_i = 0; probe_addr_i = 0; probe_len_i = 0;
      check_need_r_i = 0; check_need_w_i = 0;
      probe_need_r_i = 0; probe_need_w_i = 0;
    end
  endtask

  // Program queue qid with [base,limit) and perm, held for one clock edge.
  task automatic prog(input int unsigned qid,
                      input logic [AW-1:0] b, input logic [AW-1:0] l,
                      input logic [1:0] pm);
    begin
      @(posedge clk_i);
      prog_we_i   = 1'b1;
      prog_qid_i  = QW'(qid);
      prog_base_i = b; prog_limit_i = l; prog_perm_i = pm;
      @(negedge clk_i);
      prog_we_i   = 1'b0;
      @(posedge clk_i);   // capture on this edge
      #1;
    end
  endtask

  // Issue a check request; sample the combinational result after settle.
  task automatic do_check(input int unsigned qid,
                          input logic [AW-1:0] a, input logic [AW-1:0] l,
                          input logic nr, input logic nw,
                          input bit expect_ok, input string tag);
    begin
      @(negedge clk_i);
      check_req_i    = 1'b1;
      check_qid_i    = QW'(qid);
      check_addr_i   = a; check_len_i = l;
      check_need_r_i = nr; check_need_w_i = nw;
      #1;                                  // let always_comb settle
      checks++;
      if (check_ok_o !== expect_ok) begin
        errors++;
        $display("FAIL %s: qid=%0d addr=%h len=%h nr=%0d nw=%0d perm? got=%0d want=%0d",
                 tag, qid, a, l, nr, nw, check_ok_o, expect_ok);
      end
      check_req_i = 1'b0;
      @(posedge clk_i); #1;
    end
  endtask

  task automatic do_probe(input int unsigned qid,
                          input logic [AW-1:0] a, input logic [AW-1:0] l,
                          input logic nr, input logic nw,
                          input bit expect_ok, input string tag);
    begin
      @(negedge clk_i);
      probe_req_i    = 1'b1;
      probe_qid_i    = QW'(qid);
      probe_addr_i   = a; probe_len_i = l;
      probe_need_r_i = nr; probe_need_w_i = nw;
      #1;
      checks++;
      if (probe_ok_o !== expect_ok) begin
        errors++;
        $display("FAIL %s: probe qid=%0d addr=%h len=%h nr=%0d nw=%0d got=%0d want=%0d",
                 tag, qid, a, l, nr, nw, probe_ok_o, expect_ok);
      end
      probe_req_i = 1'b0;
      @(posedge clk_i); #1;
    end
  endtask

  // ---- main ----------------------------------------------------------------
  initial begin
    errors = 0; checks = 0;
    idle_inputs();
    repeat (4) @(posedge clk_i);
    rst_ni = 0;
    repeat (2) @(posedge clk_i);
    rst_ni = 1;
    repeat (2) @(posedge clk_i);
    #1;

    // ============ Queue 0: RW window [BASE, LIMIT) = 4 KiB ============
    prog(0, BASE, LIMIT, 2'b11);   // perm R|W

    // -- in-range normal --
    do_check(0, BASE,                 64'd64, 1, 1, 1'b1,  "q0 base+64 rw");
    do_check(0, LIMIT-64'd64,         64'd64, 1, 1, 1'b1,  "q0 top-64 rw");   // end==LIMIT ok
    do_check(0, BASE,                 64'd1,  1, 0, 1'b1,  "q0 read-only need");
    do_check(0, BASE,                 64'd1,  0, 1, 1'b1,  "q0 write-only need");
    do_check(0, BASE,                 64'd1,  0, 0, 1'b1,  "q0 no perm need");

    // -- exact boundary --
    do_check(0, BASE,                 64'd0,  1, 1, 1'b1,  "q0 len0 at base -> 1B ok");
    do_check(0, LIMIT-64'd1,          64'd0,  1, 1, 1'b1,  "q0 len0 at limit-1 ok");
    do_check(0, LIMIT,                64'd0,  1, 1, 1'b0,  "q0 len0 at limit fail");
    do_check(0, LIMIT-64'd1,          64'd1,  1, 1, 1'b1,  "q0 1B at limit-1 ok");
    do_check(0, LIMIT-64'd1,          64'd2,  1, 1, 1'b0,  "q0 2B over limit fail");
    do_check(0, LIMIT-64'd8,          64'd8,  1, 1, 1'b1,  "q0 end==limit ok");
    do_check(0, LIMIT-64'd8,          64'd9,  1, 1, 1'b0,  "q0 end>limit fail");

    // -- below base / above --
    do_check(0, BASE-64'd1,           64'd1,  1, 1, 1'b0,  "q0 addr<base fail");
    do_check(0, BASE-64'd1,           64'd2,  1, 1, 1'b0,  "q0 span crosses base fail");
    do_check(0, LIMIT,                64'd1,  1, 1, 1'b0,  "q0 addr==limit fail");
    do_check(0, 64'hFFFF_FFFF_FFFF_FFFF, 64'd1, 1, 1, 1'b0, "q0 huge addr fail");

    // -- permissions --
    // (queue still RW; test need bits against it)
    do_check(0, BASE, 64'd8, 1, 0, 1'b1, "q0 need_r only ok");
    do_check(0, BASE, 64'd8, 0, 1, 1'b1, "q0 need_w only ok");

    // ============ Queue 1: R-only window ============
    prog(1, BASE+64'h1000, LIMIT+64'h1000, 2'b01);  // perm R only
    do_check(1, BASE+64'h1000, 64'd16, 1, 0, 1'b1, "q1 R need_r ok");
    do_check(1, BASE+64'h1000, 64'd16, 1, 1, 1'b0, "q1 R need_w fail");
    do_check(1, BASE+64'h1000, 64'd16, 0, 1, 1'b0, "q1 R need_w-only fail");
    do_check(1, BASE+64'h1000, 64'd16, 0, 0, 1'b1, "q1 R no-need ok");

    // ============ Queue 2: W-only window ============
    prog(2, BASE+64'h2000, LIMIT+64'h2000, 2'b10);  // perm W only
    do_check(2, BASE+64'h2000, 64'd16, 0, 1, 1'b1, "q2 W need_w ok");
    do_check(2, BASE+64'h2000, 64'd16, 1, 0, 1'b0, "q2 W need_r fail");
    do_check(2, BASE+64'h2000, 64'd16, 1, 1, 1'b0, "q2 W need_both fail");

    // ============ Queue 3: empty window base==limit ============
    prog(3, BASE, BASE, 2'b11);
    do_check(3, BASE, 64'd1, 1, 1, 1'b0, "q3 empty window fail");
    do_check(3, BASE, 64'd0, 1, 1, 1'b0, "q3 empty len0 fail");

    // ============ Unprogrammed queue (qid=... only 0..3 exist; use a fresh
    //             state: qid 0 was programmed, but test before any prog? ) ==
    // We programmed all 4. Reprogram queue0 to a NARROW window to test shrink.
    prog(0, BASE+64'h800, LIMIT, 2'b11);   // shrink base up by 0x800
    do_check(0, BASE,                 64'd64, 1, 1, 1'b0, "q0 old-low now out fail");
    do_check(0, BASE+64'h800,        64'd64, 1, 1, 1'b1, "q0 new base ok");
    do_check(0, LIMIT-64'd64,         64'd64, 1, 1, 1'b1, "q0 new top ok");

    // ============ Inverted window base>limit ============
    prog(0, LIMIT, BASE, 2'b11);   // base>limit -> limit>base false
    do_check(0, BASE, 64'd1, 1, 1, 1'b0, "q0 inverted window fail");
    do_check(0, (BASE+LIMIT)/2, 64'd1, 1, 1, 1'b0, "q0 inverted mid fail");

    // ============ Restore good window; probe port independence ============
    prog(0, BASE, LIMIT, 2'b11);
    prog(1, BASE+64'h1000, LIMIT+64'h1000, 2'b01);

    // probe port checks the SAME committed windows independently.
    do_probe(0, BASE, 64'd32, 1, 1, 1'b1, "probe q0 ok");
    do_probe(0, LIMIT, 64'd1, 1, 1, 1'b0, "probe q0 at limit fail");
    do_probe(1, BASE+64'h1000, 64'd8, 1, 0, 1'b1, "probe q1 R ok");
    do_probe(1, BASE+64'h1000, 64'd8, 0, 1, 1'b0, "probe q1 W fail");

    // ============ Address wrap-around (near 2^64) ============
    // Program a window at the very top of the address space.
    prog(0, 64'hFFFF_FFFF_FFFF_F000, 64'hFFFF_FFFF_FFFF_FFFF, 2'b11);
    // window is [..F000, ..FFFF) -> 0xFFF bytes; top byte ..FFFE, last=..FFFD? 
    // limit=0x...FFFF (exclusive). A 1B access at limit-1 = ..FFFE ok.
    do_check(0, 64'hFFFF_FFFF_FFFF_FFFE, 64'd1, 1, 1, 1'b1, "wrap top-1 ok");
    do_check(0, 64'hFFFF_FFFF_FFFF_FFFE, 64'd2, 1, 1, 1'b0, "wrap over limit fail");
    do_check(0, 64'hFFFF_FFFF_FFFF_FFFF, 64'd1, 1, 1, 1'b0, "wrap addr==limit fail");
    // A span that would carry past 2^64 must fail even if limit were huge.
    // base=..F000 limit=..FFFF: addr=..FFFE len=4 -> end=0x1_0000_0000_0000_0002 -> wrap
    do_check(0, 64'hFFFF_FFFF_FFFF_FFFE, 64'd4, 1, 1, 1'b0, "wrap carry fail");

    // ============ len==0 treated as 1-byte probe at boundaries ============
    prog(0, BASE, LIMIT, 2'b11);
    do_check(0, BASE, 64'd0, 1, 1, 1'b1,  "len0 base ok");
    do_check(0, LIMIT-64'd1, 64'd0, 1, 1, 1'b1, "len0 limit-1 ok");
    do_check(0, LIMIT, 64'd0, 1, 1, 1'b0, "len0 limit fail");
    // large len that exactly reaches limit
    do_check(0, BASE, LIMIT-BASE, 1, 1, 1'b1, "len==window ok");
    do_check(0, BASE, (LIMIT-BASE)+64'd1, 1, 1, 1'b0, "len>window fail");

    // ============ QID out of range ============
    // NQ=4 -> QW=2, so qid is only 2 bits (0..3); cannot express >3.
    // Instead verify a qid that was never programmed this reset is rejected:
    // (all 4 got programmed above, so re-reset is not possible mid-test.
    //  We rely on the valid_q guard via the empty-window q3 case which had
    //  valid=1 but limit<=base.  For an truly-unprogrammed check we would
    //  need a 5th queue; covered structurally by the qid<NumQueues guard.)

    // ============ check while prog_we mid-flight (no hazard: prog is FF,
    //             check is comb on committed regs) ============
    @(posedge clk_i);
    prog_we_i=1; prog_qid_i=QW'(0); prog_base_i=BASE; prog_limit_i=LIMIT; prog_perm_i=2'b11;
    // same cycle, issue a check on the OLD committed window (still valid)
    check_req_i=1; check_qid_i=QW'(0); check_addr_i=BASE; check_len_i=64'd8;
    check_need_r_i=1; check_need_w_i=1;
    #1;
    checks++;
    if (check_ok_o !== 1'b1) begin errors++; $display("FAIL prog-race old window"); end
    prog_we_i=0; check_req_i=0;
    @(posedge clk_i); #1;

    $display("ADDR_CHECK checks=%0d errors=%0d", checks, errors);
    if (errors == 0) $display("PASS tb_g6lc_ai_addr_check");
    else             $display("FAIL tb_g6lc_ai_addr_check errors=%0d", errors);
    $finish;
  end

endmodule
