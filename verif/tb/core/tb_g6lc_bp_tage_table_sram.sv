// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Part III-3a directed test for g6lc_bp_tage_table USE_SRAM.
//
// Instantiates two functionally-equivalent tables side by side:
//   dut_f : USE_SRAM=0, NR_ENTRIES=64  (flop array, IDX_BITS=6)
//   dut_s : USE_SRAM=1, NR_ENTRIES=512 (banked tc_sram, IDX_BITS=9)
// Both see the same logical index/tag/update stream (the index is zero
// extended/truncated to each instance's IDX_BITS). After every operation the
// two instances' hit_o/taken_o/ctr_o/useful_o must be identical, and a set of
// absolute checks pins the exact ctr/u behaviour:
//   reset -> all miss; alloc -> hit with exact ctr; saturating ctr up/down;
//   wk hit -> useful; decay_useful -> useful clears in 1 cycle (hit/ctr
//   intact); flush -> hit+useful clear in 1 cycle.
//
// Lane convention: lookup port 0 -> entry E0/T0, port 1 -> entry E1/T1.
// hit_o/taken_o/useful_o are [1:0] with bit0=lane0, bit1=lane1.
// ctr_o is [1:0][2:0]; a 6'b literal is {lane1_ctr, lane0_ctr}.
// taken_o/ctr_o report the stored counter regardless of hit (raw read).
module tb_g6lc_bp_tage_table_sram;

  localparam int unsigned NL = 2;   // lookup ports (fetch slots)

  logic        clk = 0;
  logic        rst_n = 0;
  logic        flush = 0;
  logic        decay = 0;

  // Common logical stimulus (index is 9b; flop instance uses [5:0]).
  logic [8:0]   idx_a, idx_b;
  logic [7:0]   tag_a, tag_b;
  logic         upd_valid = 0, upd_alloc = 0, upd_weak = 0, upd_taken = 0;
  logic [8:0]   upd_idx;
  logic [7:0]   upd_tag;

  // dut_f (flop) port nets -- IDX_BITS=6, single update index/tag
  logic [NL-1:0][5:0]  idx_f;
  logic [5:0]         upd_idx_f;
  logic [NL-1:0][7:0] tag_f;
  logic [7:0]         upd_tag_f;
  logic [NL-1:0]      hit_f, taken_f, useful_f;
  logic [NL-1:0][2:0] ctr_f;

  // dut_s (sram) port nets -- IDX_BITS=9, single update index/tag
  logic [NL-1:0][8:0]  idx_s;
  logic [8:0]         upd_idx_s;
  logic [NL-1:0][7:0] tag_s;
  logic [7:0]         upd_tag_s;
  logic [NL-1:0]      hit_s, taken_s, useful_s;
  logic [NL-1:0][2:0] ctr_s;

  // Drive both instances from the same logical index/tag/update.
  assign idx_f[0]     = idx_a[5:0];
  assign idx_f[1]     = idx_b[5:0];
  assign tag_f        = {tag_b, tag_a};   // [0]=tag_a (lane0), [1]=tag_b
  assign upd_idx_f    = upd_idx[5:0];
  assign upd_tag_f    = upd_tag;

  assign idx_s[0]     = idx_a;
  assign idx_s[1]     = idx_b;
  assign tag_s        = {tag_b, tag_a};
  assign upd_idx_s    = upd_idx;
  assign upd_tag_s    = upd_tag;

  always #5 clk = ~clk;

  g6lc_bp_tage_table #(
      .NR_ENTRIES (64),
      .TAG_BITS   (8),
      .IDX_BITS   (6),
      .NR_LOOKUPS (NL),
      .USE_SRAM   (1'b0)
  ) dut_f (
      .clk_i(clk), .rst_ni(rst_n), .flush_i(flush),
      .index_i(idx_f), .tag_i(tag_f),
      .hit_o(hit_f), .taken_o(taken_f), .ctr_o(ctr_f), .useful_o(useful_f),
      .update_valid_i(upd_valid), .update_index_i(upd_idx_f),
      .update_tag_i(upd_tag_f), .update_taken_i(upd_taken),
      .update_alloc_i(upd_alloc), .update_weak_i(upd_weak),
      .decay_useful_i(decay)
  );

  g6lc_bp_tage_table #(
      .NR_ENTRIES (512),
      .TAG_BITS   (8),
      .IDX_BITS   (9),
      .NR_LOOKUPS (NL),
      .USE_SRAM   (1'b1)
  ) dut_s (
      .clk_i(clk), .rst_ni(rst_n), .flush_i(flush),
      .index_i(idx_s), .tag_i(tag_s),
      .hit_o(hit_s), .taken_o(taken_s), .ctr_o(ctr_s), .useful_o(useful_s),
      .update_valid_i(upd_valid), .update_index_i(upd_idx_s),
      .update_tag_i(upd_tag_s), .update_taken_i(upd_taken),
      .update_alloc_i(upd_alloc), .update_weak_i(upd_weak),
      .decay_useful_i(decay)
  );

  int errors = 0;

  task automatic tick();
    @(posedge clk); #1;
  endtask

  // 1 on exact equivalence between the flop and sram instances.
  function automatic bit eq();
    return (hit_f === hit_s) && (taken_f === taken_s) &&
           (ctr_f  === ctr_s)  && (useful_f === useful_s);
  endfunction

  task automatic chk(input bit cond, input string name);
    if (!cond) begin
      errors++;
      $display("FAIL %s @%0t  f: hit=%b taken=%b ctr=%b u=%b | s: hit=%b taken=%b ctr=%b u=%b",
               name, $time, hit_f, taken_f, ctr_f, useful_f,
               hit_s, taken_s, ctr_s, useful_s);
    end
  endtask

  // Check flop==sram AND flop matches the expected per-lane values.
  // (The FAIL line prints both instances' full outputs, so an equivalence
  // miss and a value miss are both diagnosable from the same `name`.)
  task automatic check2(input bit [NL-1:0] eh, input bit [NL-1:0] et,
                        input logic [NL-1:0][2:0] ec, input bit [NL-1:0] eu,
                        input string name);
    chk(eq(), name);
    chk((hit_f === eh) && (taken_f === et) && (ctr_f === ec) &&
           (useful_f === eu), name);
  endtask

  task automatic upd_off();
    upd_valid = 0; upd_alloc = 0; upd_weak = 0; upd_taken = 0;
    upd_idx = '0; upd_tag = '0;
  endtask

  // One update beat: drive update ports, clock once, return to idle.
  task automatic do_update(input bit alloc, input bit taken, input bit wk,
                           input logic [8:0] i, input logic [7:0] t);
    upd_valid = 1; upd_alloc = alloc; upd_taken = taken; upd_weak = wk;
    upd_idx = i; upd_tag = t;
    @(posedge clk); #1;
    upd_off();
  endtask

  // Point both lookup lanes; outputs settle combinationally (#1, no edge).
  task automatic look(input logic [8:0] a, input logic [8:0] b,
                      input logic [7:0] ta, input logic [7:0] tb);
    idx_a = a; idx_b = b; tag_a = ta; tag_b = tb;
    #1;
  endtask

  localparam logic [8:0] E0 = 9'd5;    // entry under test (lane 0)
  localparam logic [7:0] T0 = 8'hA5;
  localparam logic [8:0] E1 = 9'd9;    // second entry (lane 1)
  localparam logic [7:0] T1 = 8'h3C;

  initial begin
    // ---------- reset ----------
    idx_a = '0; idx_b = '0; tag_a = '0; tag_b = '0;
    upd_off(); flush = 0; decay = 0;
    repeat (4) @(posedge clk);
    rst_n = 1;
    @(posedge clk); #1;

    // ---------- 1. all miss after reset ----------
    look(E0, E1, T0, T1);
    check2(2'b00, 2'b00, 6'b000000, 2'b00, "reset_miss");

    // ---------- 2. allocate E0 taken -> ctr=100 ----------
    upd_off();
    do_update(1'b1, 1'b1, 1'b0, E0, T0);   // alloc, taken -> ctr 100
    look(E0, E1, T0, T1);
    // lane0 hits E0; lane1 (E1) still misses
    check2(2'b01, 2'b01, 6'b000100, 2'b00, "alloc_hit_e0");

    // ---------- 3. allocate E1 not-taken -> ctr=011 ----------
    do_update(1'b1, 1'b0, 1'b0, E1, T1);   // alloc, !taken -> ctr 011
    look(E0, E1, T0, T1);
    check2(2'b11, 2'b01, 6'b011100, 2'b00, "alloc_hit_e1");

    // wrong tag on E0 must miss on lane0 even though index matches;
    // taken_o/ctr_o still report the stored counter (raw read).
    look(E0, E1, 8'h00, T1);
    check2(2'b10, 2'b01, 6'b011100, 2'b00, "tag_mismatch_miss");
    look(E0, E1, T0, T1);                  // restore

    // ---------- 4. saturate ctr up on E0 (taken hit-updates) ----------
    // E0 ctr=100. +1 each taken update; saturates at 111.
    do_update(1'b0, 1'b1, 1'b0, E0, T0);   // 100->101
    do_update(1'b0, 1'b1, 1'b0, E0, T0);   // 101->110
    do_update(1'b0, 1'b1, 1'b0, E0, T0);   // 110->111
    do_update(1'b0, 1'b1, 1'b0, E0, T0);   // 111->111 (sat)
    look(E0, E1, T0, T1);
    check2(2'b11, 2'b01, 6'b011111, 2'b00, "ctr_sat_up");

    // ---------- 5. saturate ctr down on E0 (not-taken hit-updates) ----------
    // 111 -> 110,101,100,011,010,001,000 then stays 000.
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 111->110
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 110->101
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 101->100
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 100->011
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 011->010
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 010->001
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 001->000
    do_update(1'b0, 1'b0, 1'b0, E0, T0);   // 000->000 (sat)
    look(E0, E1, T0, T1);
    check2(2'b11, 2'b00, 6'b011000, 2'b00, "ctr_sat_down");

    // ---------- 6. wk hit-update sets useful on E1 ----------
    // E1 ctr=011; wk+not-taken hit -> ctr 011->010, u=1.
    do_update(1'b0, 1'b0, 1'b1, E1, T1);
    look(E0, E1, T0, T1);
    check2(2'b11, 2'b00, 6'b010000, 2'b10, "weak_sets_useful");

    // ---------- 7. decay_useful clears u in 1 cycle, hit/ctr intact ----------
    decay = 1;
    @(posedge clk); #1;
    decay = 0;
    look(E0, E1, T0, T1);
    check2(2'b11, 2'b00, 6'b010000, 2'b00, "decay_clears_useful");

    // ---------- 8. flush clears hit+useful in 1 cycle ----------
    flush = 1;
    @(posedge clk); #1;
    flush = 0;
    look(E0, E1, T0, T1);
    // valid=0 -> miss; stored ctr still reads back (E0=000, E1=010).
    check2(2'b00, 2'b00, 6'b010000, 2'b00, "flush_clears");

    // ---------- 9. sram-only: entries beyond the flop table's 64 ----------
    // (equivalence vs flop is meaningless here; check absolute hit only)
    upd_off();
    do_update(1'b1, 1'b1, 1'b0, 9'd300, 8'h77);   // alloc sram[300] taken
    idx_a = 9'd300; idx_b = '0; tag_a = 8'h77; tag_b = '0; #1;
    chk(hit_s[0] && (ctr_s[0] === 3'b100) && taken_s[0], "sram_wide_alloc");
    upd_off();
    do_update(1'b1, 1'b0, 1'b0, 9'd511, 8'hEE);   // alloc sram[511] !taken
    idx_a = '0; idx_b = 9'd511; tag_a = '0; tag_b = 8'hEE; #1;
    chk(hit_s[1] && (ctr_s[1] === 3'b011) && !taken_s[1], "sram_wide_alloc511");
    upd_off();

    if (errors == 0) begin
      $display("PASS tb_g6lc_bp_tage_table_sram");
    end else begin
      $display("FAIL tb_g6lc_bp_tage_table_sram errors=%0d", errors);
    end
    $finish;
  end

endmodule
