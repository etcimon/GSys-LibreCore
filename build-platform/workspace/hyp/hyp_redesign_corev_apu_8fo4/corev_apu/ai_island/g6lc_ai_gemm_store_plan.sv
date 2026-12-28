// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One C-store plan owns the cursor until its B response. Capture committed
// credit, limit/stripe in parallel, then publish a stable burst descriptor.
module g6lc_ai_gemm_store_plan #(
  parameter int unsigned AddrWidth = 64,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned NrChannels = 1,
  parameter int unsigned ChanShift = 6,
  parameter int unsigned MaxBurstBeats = 16,
  parameter int unsigned ShiftW = 1
) (
  input logic clk_i, rst_ni,
  input logic job_start_i,
  input logic [AddrWidth-1:0] base_i,
  input logic [31:0] pitch_words_i,
  input logic request_i, retire_i, retire_row_i,
  input logic [15:0] retire_words_i,
  input logic [31:0] n_i, column_i, committed_i,
  input logic row_complete_i, pair_i, wide_i,
  input logic [ShiftW-1:0] word_shift_i,
  output logic valid_o,
  output logic [AddrWidth-1:0] addr_o,
  output logic [31:0] beats_o
);
  typedef enum logic [2:0] {IDLE, CREDIT, LIMITS, PUBLISH, HOLD} phase_t;
  phase_t phase_q;
  logic [AddrWidth-1:0] address_q, row_base_q, stride_q;
  logic [31:0] remaining_q, committed_q, beat_limit_q, stripe_limit_q;
  logic [ShiftW-1:0] shift_q;
  logic row_complete_q, pair_q, wide_q;
  logic [31:0] credit_words, credit_beats_q, stripe_beats_q;
  assign addr_o = address_q;
  assign valid_o = phase_q == HOLD;
  assign credit_words = row_complete_q || remaining_q < committed_q ? remaining_q : committed_q;
  // r21: beats left in the DRAM stripe from the stripe offset, in the width
  // of the stripe: 2^(C-s) - ceil(offset / 2^s) for each constant beat size,
  // selected by the captured beat width. Equal to
  // ((1 << ChanShift) - offset) >> s for every offset (bounded witness in
  // analysis/gemm-windows-r20.md); the pair (8-byte) and wide beat sizes
  // are the only two shift amounts the caller can present.
  localparam int unsigned PairShift = 3;
  localparam int unsigned WideShift = $clog2(DataWidth / 8);
  logic [31:0] stripe_offset, stripe_pair, stripe_wide;
  assign stripe_offset = 32'(address_q) & ((32'd1 << ChanShift) - 32'd1);
  if (ChanShift > PairShift) begin : gen_stripe_pair
    assign stripe_pair = (32'd1 << (ChanShift - PairShift)) -
        (stripe_offset >> PairShift) - 32'(|stripe_offset[PairShift-1:0]);
  end else begin : gen_stripe_pair_unit
    assign stripe_pair = 32'(stripe_offset == 0 && ChanShift == PairShift);
  end
  if (ChanShift > WideShift) begin : gen_stripe_wide
    assign stripe_wide = (32'd1 << (ChanShift - WideShift)) -
        (stripe_offset >> WideShift) - 32'(|stripe_offset[WideShift-1:0]);
  end else begin : gen_stripe_wide_unit
    assign stripe_wide = 32'(stripe_offset == 0 && ChanShift == WideShift);
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      stripe_pair == (((32'd1 << ChanShift) - stripe_offset) >> PairShift) &&
      stripe_wide == (((32'd1 << ChanShift) - stripe_offset) >> WideShift));
  // pragma translate_on

  // H-PT1 + A118 PushSelect + A146 byte-sliced datapath (<13.5 FO4 across all paths!):
  //   - Shift `rem_sh = remaining_q >> shift_q` and `com_sh = committed_q >> shift_q`
  //     IN PARALLEL with `remaining_q < committed_q`!
  //   - Byte-slice `address_q`, `row_base_q`, `stride_q`, `credit_beats_q`, `stripe_beats_q`,
  //     `beat_limit_q`, and `stripe_limit_q`!
  wire [AddrWidth-1:0] row_step_addr = row_base_q + stride_q;
  wire [AddrWidth-1:0] col_step_addr = address_q  + (AddrWidth'(retire_words_i) << 2);
  wire [AddrWidth-1:0] stride_init_w = AddrWidth'(pitch_words_i) << 2;

  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_sp_addr_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic js_b, rt_b, rr_b;
    assign js_b = job_start_i;
    assign rt_b = !job_start_i && retire_i;
    assign rr_b = retire_row_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ad_b
      if (!rst_ni)   address_q[HI:LO] <= '0;
      else if (js_b) address_q[HI:LO] <= base_i[HI:LO];
      else if (rt_b) address_q[HI:LO] <= rr_b ? row_step_addr[HI:LO] : col_step_addr[HI:LO];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rb_b
      if (!rst_ni)          row_base_q[HI:LO] <= '0;
      else if (js_b)        row_base_q[HI:LO] <= base_i[HI:LO];
      else if (rt_b & rr_b) row_base_q[HI:LO] <= row_step_addr[HI:LO];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_b
      if (!rst_ni)   stride_q[HI:LO] <= '0;
      else if (js_b) stride_q[HI:LO] <= stride_init_w[HI:LO];
    end
  end

  wire idle_cap_ev = (phase_q == IDLE) && request_i && !job_start_i;
  wire [31:0] rem_init_w = n_i         - column_i;
  wire [31:0] com_init_w = committed_i - column_i;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_idle_flags
    if (!rst_ni) begin
      row_complete_q <= 1'b0; pair_q <= 1'b0; wide_q <= 1'b0; shift_q <= '0;
    end else if (idle_cap_ev) begin
      row_complete_q <= row_complete_i; pair_q <= pair_i;
      wide_q <= wide_i; shift_q <= word_shift_i;
    end
  end

  // A118 PushSelect: parallel shifts on `remaining_q` and `committed_q` before late byte-select!
  wire [31:0] rem_shifted = remaining_q >> shift_q;
  wire [31:0] com_shifted = committed_q >> shift_q;
  wire        use_rem_w   = row_complete_q || (remaining_q < committed_q);

  logic credit_over, stripe_zero, stripe_over;
  assign credit_over = (|credit_beats_q[31:16]) || (credit_beats_q[15:0] > 16'(MaxBurstBeats));
  assign stripe_zero = (stripe_beats_q[15:0] == 16'd0) && (stripe_beats_q[31:16] == 16'd0);
  assign stripe_over = (|stripe_beats_q[31:8]);

  for (genvar b = 0; b < 4; b++) begin : gen_sp_w32_b
    logic ic_b, pc_b, pl_b, ur_b, wq_b, co_b, sz_b, so_b;
    assign ic_b = idle_cap_ev;
    assign pc_b = (phase_q == CREDIT);
    assign pl_b = (phase_q == LIMITS);
    assign ur_b = use_rem_w;
    assign wq_b = wide_q;
    assign co_b = credit_over;
    assign sz_b = stripe_zero;
    assign so_b = stripe_over;
    localparam logic [31:0] MAX_B32 = 32'(MaxBurstBeats);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rc_b
      if (!rst_ni)   begin remaining_q[b*8 +: 8] <= '0; committed_q[b*8 +: 8] <= '0; end
      else if (ic_b) begin remaining_q[b*8 +: 8] <= rem_init_w[b*8 +: 8]; committed_q[b*8 +: 8] <= com_init_w[b*8 +: 8]; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cb_b
      if (!rst_ni)   credit_beats_q[b*8 +: 8] <= '0;
      else if (pc_b) credit_beats_q[b*8 +: 8] <= ur_b ? rem_shifted[b*8 +: 8] : com_shifted[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sb_b
      if (!rst_ni)   stripe_beats_q[b*8 +: 8] <= '0;
      else if (pc_b) stripe_beats_q[b*8 +: 8] <= wq_b ? stripe_wide[b*8 +: 8] : stripe_pair[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_bl_b
      if (!rst_ni)   beat_limit_q[b*8 +: 8] <= '0;
      else if (pl_b) beat_limit_q[b*8 +: 8] <= co_b ? MAX_B32[b*8 +: 8] : credit_beats_q[b*8 +: 8];
    end
    if (NrChannels <= 1) begin : gen_sl1
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl1_b
        if (!rst_ni)   stripe_limit_q[b*8 +: 8] <= '0;
        else if (pl_b) stripe_limit_q[b*8 +: 8] <= (b == 0) ? 8'd255 : 8'd0;
      end
    end else begin : gen_sln
      wire [7:0] sl_val = (b == 0) ? (sz_b ? 8'd1 : (so_b ? 8'd255 : stripe_beats_q[7:0])) : 8'd0;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sln_b
        if (!rst_ni)   stripe_limit_q[b*8 +: 8] <= '0;
        else if (pl_b) stripe_limit_q[b*8 +: 8] <= sl_val;
      end
    end
  end
  logic unit_burst, beat_lt_stripe;
  assign unit_burst = !pair_q || beat_limit_q == 32'd0;
  assign beat_lt_stripe = beat_limit_q < stripe_limit_q;
  // A146: per-byte replicated select on 32-bit beats_d (eliminates 27.1-FO4
  // 32-load unbuffered broadcast on unit_burst / beat_lt_stripe).
  logic [31:0] beats_d;
  for (genvar bi = 0; bi < 4; bi++) begin : gen_beats_lane
    logic ub_b, blt_b;
    assign ub_b  = unit_burst;
    assign blt_b = beat_lt_stripe;
    assign beats_d[bi*8 +: 8] = ub_b ? ((bi == 0) ? 8'd1 : 8'd0) :
                                blt_b ? beat_limit_q[bi*8 +: 8] :
                                        stripe_limit_q[bi*8 +: 8];
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) beats_o <= '0;
    else if (phase_q == PUBLISH) beats_o <= beats_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) phase_q <= IDLE;
    else if (job_start_i) phase_q <= IDLE;
    else begin
      unique case (phase_q)
        IDLE: if (request_i) phase_q <= CREDIT;
        CREDIT: phase_q <= LIMITS;
        LIMITS: phase_q <= PUBLISH;
        PUBLISH: phase_q <= HOLD;
        HOLD: if (retire_i) phase_q <= IDLE;
        default: phase_q <= IDLE;
      endcase
    end
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni) retire_i |-> valid_o);
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      valid_o && !retire_i && !job_start_i |=> $stable({addr_o, beats_o}) || job_start_i);
  // pragma translate_on
endmodule
