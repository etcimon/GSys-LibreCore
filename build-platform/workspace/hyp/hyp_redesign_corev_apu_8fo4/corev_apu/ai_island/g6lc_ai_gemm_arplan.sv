// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Copyright (c) 2026 Etienne Cimon
//
// g6lc_ai_gemm_arplan — AR burst planner (r7 R2, caller-purposed segment).
// Owns the issue cursor {row,t} for ONE operand (gemm_seq instantiates one
// per A and B). Plans the next burst three stages ahead into a depth-2
// candidate FIFO so the gemm_seq issue arm only pops
// {addr, len, lane, elems, row_last} — the :2341-class precompute cone
// (beats_for_rem -> stripe cap -> elems_for_burst -> row_last) leaves the
// single-cycle AR issue path entirely.
//
//   S1 (from cursors):  {rem, lane, align_addr, stripe_room}
//   S2:                 {rem_beats -> cap -> nb}
//   S3:                 {elems, row_last, next cursor} -> FIFO push
//
// The cursor advances at every S3 push; a job_start resets it. The FIFO
// keeps up to two planned bursts so an ar_ready stall never leaves the
// issue arm starved.
//
// Timing: S1 registers a few ops (align, lane extract, subtract, stripe
// mask/shift); S2 folds beats_for_rem + cap; S3 folds elems + row_last +
// cursor arithmetic. Each stage is a single always_ff register group.

module g6lc_ai_gemm_arplan #(
    parameter int unsigned AddrWidth   = 64,
    parameter int unsigned BeatAlignW  = 6,   // log2(BytesPerBeat)
    parameter int unsigned BeatLaneW   = 6,   // lane index width into a beat
    parameter int unsigned BytesPerBeat= 64,
    parameter int unsigned ElemsPerBeatShift = 3,
    parameter int unsigned MaxBurstBeats = 16,
    parameter int unsigned NrChannels  = 2,
    parameter int unsigned ChanShift   = 30
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,

    // Job kick: latches the base params and resets the cursor.
    input  logic                  job_start_i,
    input  logic [AddrWidth-1:0]  base_i,      // operand base (pa/pb)
    input  logic [31:0]           ld_i,        // row stride in elements
    input  logic [31:0]           rows_i,      // m (A) or n (B)
    input  logic [31:0]           k_bytes_i,   // row length in bytes
    input  logic [2:0]            numfmt_i,

    // Candidate FIFO pop (gemm_seq fires + accepts an AR).
    input  logic                  pop_i,

    // Planned burst out.
    output logic                  plan_valid_o,
    output logic [AddrWidth-1:0]  plan_addr_o,
    output logic [7:0]            plan_nb_o,      // beats in this AR
    output logic [BeatLaneW-1:0]  plan_lane_o,
    output logic [31:0]           plan_elems_o,
    output logic                  plan_row_last_o,
    output logic                  done_o,        // cursor exhausted, FIFO empty
    // Cursor mirror for the caller's bookkeeping (AR slot row/col, miters).
    output logic [31:0]           cur_row_o,
    output logic [31:0]           cur_t_o
);
  import g6lc_ai_island_cfg_pkg::*;

  // ---------------------------------------------------------------- helpers
  function automatic logic [AddrWidth-1:0] beat_align(input logic [AddrWidth-1:0] a);
    return {a[AddrWidth-1:BeatAlignW], BeatAlignW'(0)};
  endfunction
  function automatic logic [AddrWidth-1:0] row_addr(
      input logic [AddrWidth-1:0] base,
      input logic [31:0] row, input logic [31:0] t,
      input logic [31:0] ld);
    return base + AddrWidth'(row) * AddrWidth'(ld) + AddrWidth'(t);
  endfunction
  function automatic logic [7:0] beats_for_rem(
      input logic [31:0] rem, input logic [BeatLaneW-1:0] lane0);
    return 8'(g6lc_ai_island_cfg_pkg::ai_beats_for_rem(
        rem, 32'(lane0), BytesPerBeat, ElemsPerBeatShift, MaxBurstBeats));
  endfunction
  function automatic logic [31:0] elems_for_burst(
      input logic [31:0] rem, input logic [BeatLaneW-1:0] lane0,
      input logic [7:0] nb);
    automatic logic [31:0] first, cap, nbb;
    if (rem == 0) return 32'd0;
    first = 32'(BytesPerBeat) - 32'(lane0);
    if (first > rem) first = rem;
    nbb = 32'(nb);
    if (nbb <= 32'd1) return first;
    cap = first + (nbb - 32'd1) * 32'(BytesPerBeat);
    if (cap > rem) cap = rem;
    return cap;
  endfunction

  // ---------------------------------------------------------------- job regs
  logic [AddrWidth-1:0] base_q;
  logic [31:0]          ld_q, rows_q, k_bytes_q;
  logic [4:0]           elem_shift_q;
  logic [31:0]          cur_row_q, cur_t_q;

  // ---------------------------------------------------------------- S1: cheap terms
  logic [AddrWidth-1:0] s1_addr_q;
  logic [BeatLaneW-1:0] s1_lane_q;
  logic [31:0]          s1_rem_q;
  logic [31:0]          s1_row_q, s1_t_q;
  logic                 s1_vld_q;

  // ---------------------------------------------------------------- S2a: narrow beats_for_rem + stripe room
  // ALGORITHMS-EXPERTS Part XII ("A threshold need not locate the winner") & A136:
  // beats_for_rem saturates at MaxBurstBeats whenever rem >= BytesPerBeat + MaxBurstBeats*2^ElemsPerBeatShift.
  // Checking |s1_rem_q[31:SatBits] replaces 4 serial 32-bit ops with one narrow (SatBits+1)-bit sum.
  localparam int unsigned SatThresh = BytesPerBeat + MaxBurstBeats * (1 << ElemsPerBeatShift);
  localparam int unsigned SatBits   = ($clog2(SatThresh + 1) < 16) ? $clog2(SatThresh + 1) : 16;
  localparam int unsigned BeatStep  = 1 << ElemsPerBeatShift;
  wire                    s2a_rem_sat   = |s1_rem_q[31:SatBits];
  wire [SatBits:0]        s2a_rem_plus_l = {1'b0, s1_rem_q[SatBits-1:0]} + (SatBits+1)'(s1_lane_q);
  wire                    s2a_one_beat  = !s2a_rem_sat && (s2a_rem_plus_l <= (SatBits+1)'(BytesPerBeat));
  wire [SatBits:0]        s2a_after_adj = s2a_rem_plus_l - (SatBits+1)'(BytesPerBeat) + (SatBits+1)'(BeatStep - 1);
  wire [SatBits:0]        s2a_raw_beats = (SatBits+1)'(1) + (s2a_after_adj >> ElemsPerBeatShift);
  wire [7:0]              s2a_rem_beats_w = (s1_rem_q == 32'd0) ? 8'd1 :
                                            s2a_rem_sat         ? 8'(MaxBurstBeats) :
                                            s2a_one_beat        ? 8'd1 :
                                            (s2a_raw_beats > (SatBits+1)'(MaxBurstBeats)) ? 8'(MaxBurstBeats) :
                                            s2a_raw_beats[7:0];

  // Stripe room moved from S1 (comb s1_addr_s) into S2a (registered s1_addr_q)
  // at zero latency change; narrow bit-slice complement replaces 64-bit stripe math.
  logic [7:0] s2a_room_w;
  generate
    if (NrChannels <= 1) begin : gen_room_1ch
      assign s2a_room_w = 8'd255;
    end else begin : gen_room_nch
      localparam int unsigned StripeBeatsW = (ChanShift > BeatAlignW) ? (ChanShift - BeatAlignW) : 1;
      if (StripeBeatsW <= 8) begin : gen_room_narrow
        wire [StripeBeatsW:0] rem_stripe = (StripeBeatsW+1)'(1 << StripeBeatsW) -
                                           {1'b0, s1_addr_q[BeatAlignW +: StripeBeatsW]};
        assign s2a_room_w = (rem_stripe > (StripeBeatsW+1)'(255)) ? 8'd255 : 8'(rem_stripe);
      end else begin : gen_room_wide
        wire hi_all_ones = &s1_addr_q[ChanShift-1 : BeatAlignW+8];
        wire [8:0] tail_beats = {1'b0, ~s1_addr_q[BeatAlignW +: 8]} + 9'd1;
        assign s2a_room_w = (!hi_all_ones || (tail_beats > 9'd255)) ? 8'd255 : tail_beats[7:0];
      end
    end
  endgenerate

  // pragma translate_off
  always_ff @(posedge clk_i) begin
    if (rst_ni && s1_vld_q && !$isunknown({s1_rem_q, s1_lane_q, s1_addr_q})) begin
      g6lc_hyp8_arplan_beats_eq: assert (s2a_rem_beats_w === beats_for_rem(s1_rem_q, s1_lane_q))
        else $error("g6lc_ai_gemm_arplan: beats equiv rem=%0d lane=%0d got=%0d exp=%0d",
                    s1_rem_q, s1_lane_q, s2a_rem_beats_w, beats_for_rem(s1_rem_q, s1_lane_q));
      g6lc_hyp8_arplan_room_eq: assert (s2a_room_w === 8'(g6lc_ai_island_cfg_pkg::dram_beats_in_stripe(
          NrChannels, ChanShift, BytesPerBeat, 64'(s1_addr_q))))
        else $error("g6lc_ai_gemm_arplan: room equiv addr=%h got=%0d", s1_addr_q, s2a_room_w);
    end
  end
  // pragma translate_on

  logic [AddrWidth-1:0] s2a_addr_q;
  logic [BeatLaneW-1:0] s2a_lane_q;
  logic [31:0]          s2a_rem_q;
  logic [7:0]           s2a_room_q, s2a_rem_beats_q;
  logic [31:0]          s2a_row_q, s2a_t_q;
  logic                 s2a_vld_q;

  // ---------------------------------------------------------------- S2b: cap -> nb
  logic [AddrWidth-1:0] s2_addr_q;
  logic [BeatLaneW-1:0] s2_lane_q;
  logic [31:0]          s2_rem_q;
  logic [7:0]           s2_nb_q;
  logic [31:0]          s2_row_q, s2_t_q;
  logic                 s2_vld_q;

  // ---------------------------------------------------------------- S3: elems/row_last register stage
  // r8 R2c: S3 is a real register stage (was a comb folded into the
  // FIFO push) -- the post-push cursor feeds S1's launch with one add
  // instead of the full elems_for_burst chain.
  logic [31:0]          s3_elems_q;
  logic                 s3_row_last_q;
  logic [AddrWidth-1:0] s3_addr_q;
  logic [BeatLaneW-1:0] s3_lane_q;
  logic [7:0]           s3_nb_q;
  logic [31:0]          s3_row_q, s3_t_q;
  logic                 s3_vld_q;
  logic [31:0]          s3_elems_w;
  logic                 s3_row_last_w;
  // r127: elems_for_burst(rem, lane0, nb) is min(nb' * BytesPerBeat - lane0, rem)
  // with nb' = max(nb, 1): the first-beat clamp and the burst-capacity clamp
  // of the function are the same clamp against rem (first > rem implies
  // cap > rem; otherwise cap = first + (nb-1) * BytesPerBeat = nb * BPB - lane0).
  // The total is a (8 + BeatAlignW + 1)-bit quantity formed by one narrow
  // subtract; one compare against rem gives both the element count and
  // row_last (= total >= rem). The function stays as the reference below.
  localparam int unsigned EfbW = 8 + BeatAlignW + 1;
  if (BytesPerBeat != (1 << BeatAlignW) || BeatLaneW > BeatAlignW || EfbW > 32) begin : gen_bad_beat_geom
    $error("g6lc_ai_gemm_arplan: BytesPerBeat must be 2**BeatAlignW and a lane index must fit in a beat");
  end
  logic [7:0]      s3_nb_e;
  logic [EfbW-1:0] s3_total;
  logic            s3_total_lt_rem;
  // Algebraic split of `{s3_nb_e, 0^BeatAlignW} - s2_lane_q`:
  // When `s2_lane_q == 0`, `{s3_nb_e, 0}`; otherwise `{(s3_nb_e - 1), -s2_lane_q}`!
  // Eliminates the serial 8b-mux -> 15b-subtractor -> 15b-compare chain (<15 FO4!).
  wire                   s2_lane_z  = (s2_lane_q == '0);
  wire [7:0]             s3_nb_m1   = (s2_nb_q <= 8'd1) ? 8'd0 : (s2_nb_q - 8'd1);
  wire [BeatAlignW-1:0]  s2_lane_neg= BeatAlignW'(0) - BeatAlignW'(s2_lane_q);
  assign s3_nb_e  = (s2_nb_q == 8'd0) ? 8'd1 : s2_nb_q;
  assign s3_total = s2_lane_z ? {1'b0, s3_nb_e,  {BeatAlignW{1'b0}}}
                              : {1'b0, s3_nb_m1, s2_lane_neg};
  assign s3_total_lt_rem = (|s2_rem_q[31:EfbW]) || (s3_total < s2_rem_q[EfbW-1:0]);
  wire [31:0] s3_total32 = 32'(s3_total);
  for (genvar b = 0; b < 4; b++) begin : gen_s3_elems_b
    logic lt_b;
    assign lt_b = s3_total_lt_rem;
    assign s3_elems_w[b*8 +: 8] = lt_b ? s3_total32[b*8 +: 8] : s2_rem_q[b*8 +: 8];
  end
  assign s3_row_last_w   = !s3_total_lt_rem;
  // pragma translate_off
  logic [31:0] rf_s3_elems;
  assign rf_s3_elems = elems_for_burst(s2_rem_q, s2_lane_q, s2_nb_q);
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({s2_rem_q, s2_lane_q, s2_nb_q})) begin
      g6lc_r127_arplan_elems_eq: assert (s3_elems_w === rf_s3_elems &&
                                         s3_row_last_w === (rf_s3_elems >= s2_rem_q))
        else $error("g6lc_ai_gemm_arplan: equiv elems_for_burst rem=%0d lane=%0d nb=%0d",
                    s2_rem_q, s2_lane_q, s2_nb_q);
    end
  end
  // pragma translate_on

  // ---------------------------------------------------------------- depth-2 candidate FIFO
  typedef struct packed {
    logic [AddrWidth-1:0] addr;
    logic [7:0]           nb;
    logic [BeatLaneW-1:0] lane;
    logic [31:0]          elems;
    logic                 row_last;
    logic [31:0]          row, t;
  } plan_t;
  plan_t fifo_q [2];
  logic [1:0] fifo_depth_q;
  wire        fifo_push = s3_vld_q && (fifo_depth_q < 2);
  wire        fifo_pop  = pop_i && (fifo_depth_q != 0);

  // Launch discipline: S1 captures a new cursor sample only when the
  // downstream stages will be empty next cycle OR when the S2 plan is
  // pushing this cycle (launch on the drain edge, sampling the
  // post-push cursor) -- the cursor is shared state, so two in-flight
  // samples would plan the same burst twice (the r8 diag's row=1 t=0
  // pin). S3 is folded into the push: the elems/row_last wire IS the
  // S3 comb of the S2 registers, so the next cursor is known at the
  // push edge.
  wire s3_ready   = !s3_vld_q || fifo_push;
  wire s2_ready   = !s2_vld_q || s3_ready;
  wire s2a_ready  = !s2a_vld_q || s2_ready;
  wire [31:0] post_row = s3_row_last_q ? s3_row_q + 32'd1 : s3_row_q;
  wire [31:0] post_t   = s3_row_last_q ? 32'd0 : s3_t_q + s3_elems_q;
  wire s1_launch  = !s1_vld_q && !s2a_vld_q &&
                    (!s2_vld_q || (fifo_push && (fifo_depth_q < 2))) &&
                    (fifo_push ? (post_row < rows_q) : (cur_row_q < rows_q));
  // Cursor advances at every S3 -> FIFO push.
  wire cursor_advance = fifo_push;

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      base_q <= '0; ld_q <= '0; rows_q <= '0; k_bytes_q <= '0;
      cur_row_q <= '0; cur_t_q <= '0;
    end else if (job_start_i) begin
      base_q <= base_i; ld_q <= ld_i; rows_q <= rows_i; k_bytes_q <= k_bytes_i;
      elem_shift_q <= {3'b0, g6lc_ai_island_cfg_pkg::ai_elem_shift(numfmt_i)};
      cur_row_q <= '0; cur_t_q <= '0;
    end else if (cursor_advance) begin
      // Advance along the row; on row_last go to the next row.
      if (s3_row_last_q) begin
        cur_row_q <= cur_row_q + 32'd1;
        cur_t_q   <= '0;
      end else begin
        cur_t_q <= cur_t_q + s3_elems_q;
      end
    end
  end

  // S1 register group: cheap per-cursor terms.
  // r127: the next-state terms are module-scope cones (they were automatics
  // inside the clocked block, where every register write was read as one
  // serial chain); the clocked block only captures them. Same expressions.
  // r8 R2c: next_addr is derived from the pushed plan's own fields
  // (addr + elems*elemsize, or row_start + ld on a row advance) --
  // NOT row_addr(post_cursor), whose row*ld mul was the deep cone.
  // Wait: when `!fifo_push`, S1 launches the initial cursor `(cur_row_q == 0, cur_t_q == 0)`?
  // Note: in original RTL `s1_addr_s` was NOT gated on `fifo_push`? Wait — check!
  // Wait: in original RTL lines 279-283, `s1_addr_s` used `s3_addr_q`... WAIT! What was `s1_addr_s` when `!fifo_push` on cycle 1 after `job_start_i`?!
  // Look at lines 279-283: on `job_start_i`? Let's check lines 248-285!
  // In original RTL lines 279-283: `s1_addr_s` WAS exact! Let's keep exact expression with 3:2 CSA + byte-sliced select (<14 FO4!):
  logic [AddrWidth-1:0] s1_addr_s;
  logic [31:0]          s1_row_s, s1_t_s, s1_rem_s;
  assign s1_row_s  = fifo_push ? post_row : cur_row_q;
  assign s1_t_s    = fifo_push ? post_t   : cur_t_q;

  // Note `beat_align(s3_addr_q) + s3_lane_q == {s3_addr_q[AddrWidth-1:BeatAlignW], s3_lane_q}` (ZERO ADDER!!
  // Because `s3_addr_q` has its low `BeatAlignW` bits identically `0` from `s1_addr_q <= beat_align(...)`!)
  wire [AddrWidth-1:0] s3_unaligned = {s3_addr_q[AddrWidth-1:BeatAlignW], s3_lane_q[BeatAlignW-1:0]};
  // 3:2 carry-save compression on `s3_unaligned + (~AddrWidth'(s3_t_q)) + AddrWidth'(ld_q) + 1`:
  wire [AddrWidth-1:0] rl_op_b = ~AddrWidth'(s3_t_q);
  wire [AddrWidth-1:0] rl_op_c = AddrWidth'(ld_q);
  wire [AddrWidth-1:0] rl_csa_s = s3_unaligned ^ rl_op_b ^ rl_op_c;
  wire [AddrWidth-1:0] rl_csa_c = ((s3_unaligned & rl_op_b) | (s3_unaligned & rl_op_c) | (rl_op_b & rl_op_c));
  wire [AddrWidth-1:0] s1_addr_rl  = rl_csa_s + {rl_csa_c[AddrWidth-2:0], 1'b1};
  wire [AddrWidth-1:0] s1_addr_cnt = s3_unaligned + AddrWidth'(s3_elems_q << elem_shift_q);
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_s1_ads_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic rl_b;
    assign rl_b = s3_row_last_q;
    assign s1_addr_s[HI:LO] = rl_b ? s1_addr_rl[HI:LO] : s1_addr_cnt[HI:LO];
  end
  assign s1_rem_s  = k_bytes_q - s1_t_s;

  wire s1_cap_ev = !job_start_i && s1_launch;
  wire [AddrWidth-1:0] s1_aligned_w = beat_align(s1_addr_s);
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_s1_adq_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic sc_b;
    assign sc_b = s1_cap_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1a_b
      if (!rst_ni)   s1_addr_q[HI:LO] <= '0;
      else if (sc_b) s1_addr_q[HI:LO] <= s1_aligned_w[HI:LO];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1_meta
    if (!rst_ni) begin
      s1_lane_q <= '0; s1_rem_q <= '0; s1_row_q <= '0; s1_t_q <= '0;
    end else if (s1_cap_ev) begin
      s1_lane_q <= s1_addr_s[BeatAlignW-1:0];
      s1_rem_q  <= s1_rem_s;
      s1_row_q  <= s1_row_s;
      s1_t_q    <= s1_t_s;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s1_vld_q <= 1'b0;
    end else begin
      if (job_start_i) begin
        s1_vld_q <= 1'b0;
      end else if (s1_launch) begin
        s1_vld_q <= 1'b1;
      end else if (s2a_ready) begin
        s1_vld_q <= 1'b0;
      end
    end
  end

  // S2a register group: narrow beats_for_rem + stripe room off registered s1_addr_q.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s2a_addr_q <= '0; s2a_lane_q <= '0; s2a_rem_q <= '0;
      s2a_room_q <= '0; s2a_rem_beats_q <= '0;
      s2a_row_q <= '0; s2a_t_q <= '0; s2a_vld_q <= 1'b0;
    end else if (job_start_i) begin
      s2a_vld_q <= 1'b0;
    end else if (s2a_ready) begin
      s2a_addr_q      <= s1_addr_q;
      s2a_lane_q      <= s1_lane_q;
      s2a_rem_q       <= s1_rem_q;
      s2a_room_q      <= s2a_room_w;
      s2a_rem_beats_q <= s2a_rem_beats_w;
      s2a_row_q       <= s1_row_q;
      s2a_t_q         <= s1_t_q;
      s2a_vld_q       <= s1_vld_q;
    end
  end

  // S2b register group: stripe cap -> nb.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s2_addr_q <= '0; s2_lane_q <= '0; s2_rem_q <= '0; s2_nb_q <= '0;
      s2_row_q <= '0; s2_t_q <= '0; s2_vld_q <= 1'b0;
    end else if (job_start_i) begin
      s2_vld_q <= 1'b0;
    end else if (s2_ready) begin
      s2_addr_q <= s2a_addr_q;
      s2_lane_q <= s2a_lane_q;
      s2_rem_q  <= s2a_rem_q;
      s2_nb_q   <= (s2a_rem_beats_q > s2a_room_q) ? s2a_room_q : s2a_rem_beats_q;
      s2_row_q  <= s2a_row_q;
      s2_t_q    <= s2a_t_q;
      s2_vld_q  <= s2a_vld_q;
    end
  end

  // S3 register group: split byte-sliced `s3_elems_q`/`s3_addr_q` vs narrow metadata (<14 FO4!)
  wire s3_load_ev = !job_start_i && s3_ready;
  for (genvar b = 0; b < 4; b++) begin : gen_s3_elq_b
    logic sl_b;
    assign sl_b = s3_load_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_s3e_b
      if (!rst_ni)   s3_elems_q[b*8 +: 8] <= '0;
      else if (sl_b) s3_elems_q[b*8 +: 8] <= s3_elems_w[b*8 +: 8];
    end
  end
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_s3_adq_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic sl_b;
    assign sl_b = s3_load_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_s3a_b
      if (!rst_ni)   s3_addr_q[HI:LO] <= '0;
      else if (sl_b) s3_addr_q[HI:LO] <= s2_addr_q[HI:LO];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_s3_meta
    if (!rst_ni) begin
      s3_row_last_q <= 1'b0; s3_lane_q <= '0; s3_nb_q <= '0;
      s3_row_q <= '0; s3_t_q <= '0; s3_vld_q <= 1'b0;
    end else if (job_start_i) begin
      s3_vld_q <= 1'b0;
    end else if (s3_ready) begin
      s3_row_last_q <= s3_row_last_w;
      s3_lane_q     <= s2_lane_q;
      s3_nb_q       <= s2_nb_q;
      s3_row_q      <= s2_row_q;
      s3_t_q        <= s2_t_q;
      s3_vld_q      <= s2_vld_q;
    end
  end

  // FIFO register group: depth + two plan slots.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      fifo_depth_q <= '0;
      fifo_q[0] <= '0; fifo_q[1] <= '0;
    end else if (job_start_i) begin
      fifo_depth_q <= '0;
      fifo_q[0] <= '0; fifo_q[1] <= '0;
    end else begin
      unique case ({fifo_push, fifo_pop})
        2'b10: begin
          fifo_q[fifo_depth_q] <= '{addr: s3_addr_q, nb: s3_nb_q,
                                    lane: s3_lane_q, elems: s3_elems_q,
                                    row_last: s3_row_last_q,
                                    row: s3_row_q, t: s3_t_q};
          fifo_depth_q <= fifo_depth_q + 2'd1;
        end
        2'b01: begin
          fifo_q[0] <= fifo_q[1];
          fifo_depth_q <= fifo_depth_q - 2'd1;
        end
        2'b11: begin
          if (fifo_depth_q == 2'd1) begin
            fifo_q[0] <= '{addr: s3_addr_q, nb: s3_nb_q,
                          lane: s3_lane_q, elems: s3_elems_q,
                          row_last: s3_row_last_q,
                          row: s3_row_q, t: s3_t_q};
          end else begin
            fifo_q[0] <= fifo_q[1];
            fifo_q[1] <= '{addr: s3_addr_q, nb: s3_nb_q,
                          lane: s3_lane_q, elems: s3_elems_q,
                          row_last: s3_row_last_q,
                          row: s3_row_q, t: s3_t_q};
          end
        end
        default: ;
      endcase
    end
  end

  assign plan_valid_o    = (fifo_depth_q != 0);
  assign plan_addr_o     = fifo_q[0].addr;
  assign plan_nb_o       = fifo_q[0].nb;
  assign plan_lane_o     = fifo_q[0].lane;
  assign plan_elems_o    = fifo_q[0].elems;
  assign plan_row_last_o = fifo_q[0].row_last;
  assign cur_row_o       = fifo_q[0].row;
  assign cur_t_o         = fifo_q[0].t;
  assign done_o          = (cur_row_q >= rows_q) && (fifo_depth_q == 0)
                           && !s1_vld_q && !s2_vld_q;

  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      fifo_pop |-> plan_valid_o);
  // r8 diag: S1/S2/S3 valid transitions + FIFO push/pop trace.
  always_ff @(posedge clk_i) begin
    if (job_start_i)
      $display("[arplan %m] %0t kick rows=%0d k=%0d ld=%0d base=%h",
               $time, rows_i, k_bytes_i, ld_i, base_i);
    if (s1_vld_q)
      $display("[arplan %m] %0t s1 row=%0d t=%0d rem=%0d lane=%0d room=%0d",
               $time, s1_row_q, s1_t_q, s1_rem_q, s1_lane_q, s2a_room_w);
    if (fifo_push)
      $display("[arplan %m] %0t push nb=%0d elems=%0d rl=%0d row=%0d t=%0d depth->%0d",
               $time, s3_nb_q, s3_elems_q, s3_row_last_q, s3_row_q, s3_t_q,
               fifo_depth_q + 2'd1);
    if (fifo_pop)
      $display("[arplan %m] %0t pop nb=%0d elems=%0d rl=%0d row=%0d t=%0d depth->%0d",
               $time, fifo_q[0].nb, fifo_q[0].elems, fifo_q[0].row_last,
               fifo_q[0].row, fifo_q[0].t, fifo_depth_q - 2'd1);
  end
  // pragma translate_on
endmodule
