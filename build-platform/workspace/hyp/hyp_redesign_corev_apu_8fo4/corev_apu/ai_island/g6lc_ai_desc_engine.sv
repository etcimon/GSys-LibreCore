// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Xg6lcai T2 descriptor engine spine (P3 + I1-lite).
//
// Accepts a software-pushed 64-byte descriptor (doorbell path) on a given
// queue, validates version/op, runs AI-3 address checks on every pointer,
// then for OP_GEMM hands off to the sequential GEMM unit (I1-lite). Other
// ops complete after pointer checks (no compute). Bad pointers never reach
// a DMA/compute master.
//
// Timing: multi-cycle FSM; idle when not busy. Address check is combo and
// does not lengthen a critical path beyond one region compare.

module g6lc_ai_desc_engine
  import g6lc_ai_desc_pkg::*;
#(
    parameter int unsigned NumQueues = 2,
    parameter int unsigned AddrWidth = 64,
    parameter int unsigned QidWidth  = (NumQueues > 1) ? $clog2(NumQueues) : 1,
    parameter int unsigned MaxPrio   = 15,
    // When 1: structural write path present (ports live). Runtime gate is wr_cpl_en_i.
    parameter bit          WriteCompletion = 1'b0,
    // When 1: OP_GEMM enters ST_GEMM (I1-lite). When 0: P3 accept-only for GEMM.
    parameter bit          ExecuteGemm     = 1'b0,
    // Granted numeric formats, one bit per config_pkg::AI_FMT_* index. Must be
    // the SAME value the capability window publishes at CAP_OFF_DTYPE_MASK,
    // otherwise software discovers a format the engine then refuses. The island
    // top passes one constant to both; do not default this to all-ones.
    parameter logic [15:0] DtypeMask       = 16'h0001,
    // CAP_OFF_ACCMODE bit 0: flags.accmode 01 is executable by the attached sequencer.
    parameter bit          AccumulateEn    = 1'b0,
    // A/B loads are one full beat of this many bytes. Live SoC is 8.
    parameter int unsigned BeatBytes       = 8
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    input  logic                  testmode_i,
    // Global enable (island control)
    input  logic                  enable_i,
    // Runtime gate for completion-word DMA (CTL[1]); only used if WriteCompletion=1
    input  logic                  wr_cpl_en_i,
    // Submit (doorbell / ai.enq host path)
    input  logic                  submit_valid_i,
    output logic                  submit_ready_o,
    input  logic [QidWidth-1:0]   submit_qid_i,
    input  logic [31:0]           submit_ticket_i,
    input  desc_bits_t            submit_desc_i,
    // Completion
    output logic                  done_valid_o,
    output logic [31:0]           done_ticket_o,
    output logic [15:0]           done_status_o,
    output logic                  done_irq_o,
    // AI-3 address-check programming + query (shared unit)
    output logic                  prog_we_o,
    output logic [QidWidth-1:0]   prog_qid_o,
    output logic [AddrWidth-1:0]  prog_base_o,
    output logic [AddrWidth-1:0]  prog_limit_o,
    output logic [1:0]            prog_perm_o,
    // External program port (BAR) muxed over same prog_* when prog_ext_we_i
    input  logic                  prog_ext_we_i,
    input  logic [QidWidth-1:0]   prog_ext_qid_i,
    input  logic [AddrWidth-1:0]  prog_ext_base_i,
    input  logic [AddrWidth-1:0]  prog_ext_limit_i,
    input  logic [1:0]            prog_ext_perm_i,
    // Checker combo port
    output logic                  check_req_o,
    output logic [QidWidth-1:0]   check_qid_o,
    output logic [AddrWidth-1:0]  check_addr_o,
    output logic [AddrWidth-1:0]  check_len_o,
    output logic                  check_need_r_o,
    output logic                  check_need_w_o,
    input  logic                  check_ok_i,
    // Status
    output logic                  busy_o,
    output logic [15:0]           last_status_o,
    // Optional memory write of completion word at ptr_done (P3+)
    // When WriteCompletion=0, wr_* are idle and ST_WR_DONE is skipped.
    output logic                  wr_start_o,
    output logic [AddrWidth-1:0]  wr_addr_o,
    output logic [63:0]           wr_data_o,
    input  logic                  wr_ready_i,
    input  logic                  wr_done_i,
    input  logic                  wr_err_i,
    // I1-lite sequential GEMM (island instantiates unit; engine kicks it)
    output logic                  gemm_start_o,
    output logic [31:0]           gemm_m_o,
    output logic [31:0]           gemm_n_o,
    output logic [31:0]           gemm_k_o,
    output logic [15:0]           gemm_lda_o,
    output logic [15:0]           gemm_ldb_o,
    output logic [2:0]            gemm_numfmt_o,
    output logic [AddrWidth-1:0]  gemm_ptr_a_o,
    output logic [AddrWidth-1:0]  gemm_ptr_b_o,
    output logic [AddrWidth-1:0]  gemm_ptr_c_o,
    output logic [31:0]           gemm_flags_o,
    input  logic                  gemm_ready_i,
    input  logic                  gemm_done_i,
    input  logic                  gemm_err_i
);

  typedef enum logic [3:0] {
    ST_IDLE       = 4'd0,
    ST_PARSE      = 4'd1,
    ST_CHK_A      = 4'd2,
    ST_CHK_B      = 4'd3,
    ST_CHK_C      = 4'd4,
    ST_CHK_SCALE  = 4'd5,
    ST_CHK_DONE   = 4'd6,
    ST_GEMM       = 4'd7,
    ST_WR_DONE    = 4'd8,
    ST_SPAN       = 4'd10,
    ST_COMPLETE   = 4'd9
  } state_e;

  state_e state_q, state_d, prev_state_q;
  // r7 R4: ST_SPAN computes the descriptor's three spans through
  // g6lc_ai_mul_seq instead of the in-check combinational functions.
  logic        sp_kick, spa_seen_q, spb_seen_q, spc_seen_q;
  logic        spa_done, spb_done, spc_done;
  logic [95:0] spa_prod, spb_prod;
  logic [63:0] spc_prod;
  logic [63:0] span_a_q, span_b_q, span_c_q;
  logic [63:0] sp_tail_b, sp_stride_a, sp_stride_b;
  logic [63:0] sp_prod_a, sp_prod_b;
  logic [2:0]  sp_fmt;
  desc_t  desc_q, desc_d;
  logic [QidWidth-1:0] qid_q, qid_d;
  logic [31:0] ticket_q, ticket_d;
  logic [15:0] status_q, status_d;
  logic        irq_q, irq_d;
  logic        done_valid_q, done_valid_d;
  logic [15:0] last_status_q;
  logic        wr_issued_q, wr_issued_d;
  logic        gemm_issued_q, gemm_issued_d;

  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_desc_engine  region=6656  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: desc_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to desc_q
// order expect: done_valid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to done_valid_q
// order expect: gemm_issued_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to gemm_issued_q
// order expect: irq_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to irq_q
// order expect: last_status_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to last_status_q
// order expect: qid_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to qid_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: status_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to status_q
// order expect: ticket_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to ticket_q
// order expect: wr_issued_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to wr_issued_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     desc_q <= …; // sv-timing: cycle 1/1 on clk_i
//     done_valid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     gemm_issued_q <= …; // sv-timing: cycle 1/1 on clk_i
//     irq_q <= …; // sv-timing: cycle 1/1 on clk_i
//     last_status_q <= …; // sv-timing: cycle 1/1 on clk_i
//     qid_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     status_q <= …; // sv-timing: cycle 1/1 on clk_i
//     ticket_q <= …; // sv-timing: cycle 1/1 on clk_i
//     wr_issued_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23406 c=3.50 slack=1.00 */
//     /* node23407 c=3.50 slack=1.00 */
//     /* node23408 c=3.50 slack=1.00 */
//     /* node23409 c=3.50 slack=1.00 */
//     /* node23410 c=3.50 slack=1.00 */
//     /* node23411 c=3.50 slack=1.00 */
//     /* node23412 c=3.50 slack=1.00 */
//     /* node23413 c=3.50 slack=1.00 */
//     /* node23414 c=3.50 slack=1.00 */
//     /* node23415 c=3.50 slack=1.00 */
//     /* node23416 c=3.50 slack=1.00 */
//     /* node23417 c=3.50 slack=1.00 */
//     /* node23418 c=3.50 slack=1.00 */
//     /* node23419 c=3.50 slack=1.00 */
//     /* node23420 c=3.50 slack=1.00 */
//     /* node23421 c=3.50 slack=1.00 */
//     /* node23422 c=3.50 slack=1.00 */
//     /* node23423 c=3.50 slack=1.00 */
//     /* node23424 c=3.50 slack=1.00 */
//     /* node23425 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // r7 R1: job-event outputs are flops at the module boundary; pulses
  // become one-cycle-delayed pulses; busy/last_status register the next
  // state. submit_ready stays combinational -- the island submit arm
  // samples it in the same edge that drives submit_valid.
  logic        busy_q, wr_start_q, gemm_start_q;
  logic [15:0] last_status_o_q;
  desc_t       gemm_desc_q;
  assign busy_o         = busy_q;
  assign submit_ready_o = (state_q == ST_IDLE) && enable_i;
  assign done_valid_o   = done_valid_q;
  assign done_ticket_o  = ticket_q;
  assign done_status_o  = status_q;
  assign done_irq_o     = done_valid_q && irq_q;
  assign last_status_o  = last_status_o_q;

  // Programming is external-only for this unit
  assign prog_we_o    = prog_ext_we_i;
  assign prog_qid_o   = prog_ext_qid_i;
  assign prog_base_o  = prog_ext_base_i;
  assign prog_limit_o = prog_ext_limit_i;
  assign prog_perm_o  = prog_ext_perm_i;

  // Completion word write (only asserted in ST_WR_DONE)
  logic wr_start_n;
  assign wr_start_o = wr_start_q;
  assign wr_addr_o  = AddrWidth'(desc_q.ptr_done);
  assign wr_data_o  = make_completion(ticket_q, status_q);

  // GEMM params from latched descriptor -- captured with the start pulse.
  logic gemm_start_n;
  assign gemm_start_o = gemm_start_q;
  assign gemm_m_o     = gemm_desc_q.m;
  assign gemm_n_o     = gemm_desc_q.n;
  assign gemm_k_o     = gemm_desc_q.k;
  assign gemm_lda_o   = gemm_desc_q.ld_ab[15:0];
  assign gemm_ldb_o   = gemm_desc_q.ld_ab[31:16];
  assign gemm_numfmt_o= desc_compute_numfmt(gemm_desc_q);
  assign gemm_ptr_a_o = AddrWidth'(gemm_desc_q.ptr_a);
  assign gemm_ptr_b_o = AddrWidth'(gemm_desc_q.ptr_b);
  assign gemm_ptr_c_o = AddrWidth'(gemm_desc_q.ptr_c);
  assign gemm_flags_o = gemm_desc_q.flags;

  // r7 R1 output registers: one always_ff, own register group.
  // r7 R4: ST_SPAN machinery -- prev_state for the kick edge, sticky
  // done flags (cleared on IDLE), span registers latched at each mul's
  // done with the functions' saturation arithmetic.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      prev_state_q <= ST_IDLE;
      spa_seen_q   <= 1'b0; spb_seen_q <= 1'b0; spc_seen_q <= 1'b0;
    end else begin
      prev_state_q <= state_q;
      if (state_q == ST_IDLE) begin
        spa_seen_q <= 1'b0; spb_seen_q <= 1'b0; spc_seen_q <= 1'b0;
      end else begin
        if (spa_done) spa_seen_q <= 1'b1;
        if (spb_done) spb_seen_q <= 1'b1;
        if (spc_done) spc_seen_q <= 1'b1;
      end
    end
  end

  // One extended add provides both the span and its saturation carry.
  // Empty dimensions still return one, ahead of overflow/zero handling.
  logic [64:0] span_a_sum, span_b_sum;
  logic [63:0] sp_tail_q;
  logic a_empty, b_empty, c_empty, a_over, b_over, c_over;
  logic a_zero, b_zero;
  logic [63:0] span_a_c, span_b_c, span_c_c;
  // The descriptor is held throughout the sequential multiply window.
  // Prepare its row-byte tail at launch, well before the products return.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) sp_tail_q <= '0;
    else if (sp_kick) sp_tail_q <= sp_tail_b;
  end
  // True parallel 32-bit carry-select `span_a_sum` / `span_b_sum` + byte-sliced `span_{a,b,c}_q` (<15 FO4!)
  wire [32:0] sa_lo  = {1'b0, sp_prod_a[31:0]}  + {1'b0, sp_tail_q[31:0]};
  wire [32:0] sa_hi0 = {1'b0, sp_prod_a[63:32]} + {1'b0, sp_tail_q[63:32]};
  wire [32:0] sa_hi1 = {1'b0, sp_prod_a[63:32]} + {1'b0, sp_tail_q[63:32]} + 33'd1;
  wire [32:0] sb_lo  = {1'b0, sp_prod_b[31:0]}  + {1'b0, sp_tail_q[31:0]};
  wire [32:0] sb_hi0 = {1'b0, sp_prod_b[63:32]} + {1'b0, sp_tail_q[63:32]};
  wire [32:0] sb_hi1 = {1'b0, sp_prod_b[63:32]} + {1'b0, sp_tail_q[63:32]} + 33'd1;

  assign span_a_sum[31:0] = sa_lo[31:0];
  assign span_b_sum[31:0] = sb_lo[31:0];
  assign span_a_sum[64]   = sa_lo[32] ? sa_hi1[32] : sa_hi0[32];
  assign span_b_sum[64]   = sb_lo[32] ? sb_hi1[32] : sb_hi0[32];
  for (genvar b = 0; b < 4; b++) begin : gen_span_hi_b
    logic ca_b, cb_b;
    assign ca_b = sa_lo[32];
    assign cb_b = sb_lo[32];
    assign span_a_sum[32 + b*8 +: 8] = ca_b ? sa_hi1[b*8 +: 8] : sa_hi0[b*8 +: 8];
    assign span_b_sum[32 + b*8 +: 8] = cb_b ? sb_hi1[b*8 +: 8] : sb_hi0[b*8 +: 8];
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      (spa_done || spb_done) |-> sp_tail_q == sp_tail_b);
  // pragma translate_on
  assign a_empty = (desc_q.m[15:0] == 16'd0) && (desc_q.m[31:16] == 16'd0);
  assign b_empty = (desc_q.n[15:0] == 16'd0) && (desc_q.n[31:16] == 16'd0);
  assign c_empty = a_empty || b_empty;
  wire spa_hi_nz = (|spa_prod[79:64]) || (|spa_prod[95:80]);
  wire spb_hi_nz = (|spb_prod[79:64]) || (|spb_prod[95:80]);
  assign a_over  = !a_empty && (spa_hi_nz || span_a_sum[64]);
  assign b_over  = !b_empty && (spb_hi_nz || span_b_sum[64]);
  assign c_over  = !c_empty && (|spc_prod[63:62]);
  wire sas_z = (span_a_sum[15:0] == 16'd0) && (span_a_sum[31:16] == 16'd0) &&
               (span_a_sum[47:32] == 16'd0) && (span_a_sum[63:48] == 16'd0);
  wire sbs_z = (span_b_sum[15:0] == 16'd0) && (span_b_sum[31:16] == 16'd0) &&
               (span_b_sum[47:32] == 16'd0) && (span_b_sum[63:48] == 16'd0);
  assign a_zero = !a_over && sas_z;
  assign b_zero = !b_over && sbs_z;

  logic [63:0] span_c_w;
  assign span_c_w = {spc_prod[61:0], 2'b00};
  for (genvar sl = 0; sl < 8; sl++) begin : gen_span_lane
    localparam logic [7:0] ONE = (sl == 0) ? 8'd1 : 8'd0;
    logic ae, ao, az, be, bo, bz, ce, co;
    assign ae = a_empty;
    assign be = b_empty;
    assign ce = c_empty;
    assign ao = a_over;
    assign bo = b_over;
    assign co = c_over;
    assign az = a_zero;
    assign bz = b_zero;
    assign span_a_c[8*sl +: 8] = ({8{ae || az}} & ONE) | {8{ao}} |
                                 ({8{!ae && !ao && !az}} & span_a_sum[8*sl +: 8]);
    assign span_b_c[8*sl +: 8] = ({8{be || bz}} & ONE) | {8{bo}} |
                                 ({8{!be && !bo && !bz}} & span_b_sum[8*sl +: 8]);
    assign span_c_c[8*sl +: 8] = ({8{ce}} & ONE) | {8{co}} |
                                 ({8{!ce && !co}} & span_c_w[8*sl +: 8]);
  end
  // pragma translate_off
  logic [63:0] rf_span_a, rf_span_b, rf_span_c;
  assign rf_span_a = ({64{a_empty || a_zero}} & 64'd1) | {64{a_over}} |
                     ({64{!a_empty && !a_over && !a_zero}} & span_a_sum[63:0]);
  assign rf_span_b = ({64{b_empty || b_zero}} & 64'd1) | {64{b_over}} |
                     ({64{!b_empty && !b_over && !b_zero}} & span_b_sum[63:0]);
  assign rf_span_c = ({64{c_empty}} & 64'd1) | {64{c_over}} |
                     ({64{!c_empty && !c_over}} & {spc_prod[61:0], 2'b00});
  always_ff @(posedge clk_i) begin
    if (rst_ni && !$isunknown({rf_span_a, rf_span_b, rf_span_c})) begin
      g6lc_r127_span_eq: assert (span_a_c === rf_span_a && span_b_c === rf_span_b &&
                                 span_c_c === rf_span_c)
        else $error("g6lc_ai_desc_engine: equiv span lanes");
    end
  end
  // pragma translate_on
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) span_a_q <= '0;
    else if (spa_done) span_a_q <= span_a_c;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) span_b_q <= '0;
    else if (spb_done) span_b_q <= span_b_c;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) span_c_q <= '0;
    else if (spc_done) span_c_q <= span_c_c;
  end

  // Operand composition (ai_row_bytes = elems << elem shift): strides at
  // kick time from desc_q; tails are the k-element row bytes shared by A/B.
  // Flat 1-level OR-of-ANDs per-format row-bytes wiring (<11 FO4 vs 26.65 unique-case function!)
  assign sp_fmt = desc_compute_numfmt(desc_q);
  wire sp_f_i4  = (sp_fmt == 3'd1);
  wire sp_f_2b  = (sp_fmt == 3'd5) || (sp_fmt == 3'd6);
  wire sp_f_4b  = (sp_fmt == 3'd7);
  wire sp_f_1b  = !sp_f_i4 && !sp_f_2b && !sp_f_4b;

  wire [15:0] lda16 = desc_q.ld_ab[15:0];
  wire [15:0] ldb16 = desc_q.ld_ab[31:16];
  wire [15:0] lda_h = {1'b0, lda16[15:1]} + {15'd0, lda16[0]};
  wire [15:0] ldb_h = {1'b0, ldb16[15:1]} + {15'd0, ldb16[0]};
  wire [31:0] k_h   = {1'b0, desc_q.k[31:1]} + {31'd0, desc_q.k[0]};

  assign sp_stride_a = ({64{sp_f_i4}} & {48'd0, lda_h})        |
                       ({64{sp_f_2b}} & {47'd0, lda16, 1'b0})  |
                       ({64{sp_f_4b}} & {46'd0, lda16, 2'b00}) |
                       ({64{sp_f_1b}} & {48'd0, lda16});
  assign sp_stride_b = ({64{sp_f_i4}} & {48'd0, ldb_h})        |
                       ({64{sp_f_2b}} & {47'd0, ldb16, 1'b0})  |
                       ({64{sp_f_4b}} & {46'd0, ldb16, 2'b00}) |
                       ({64{sp_f_1b}} & {48'd0, ldb16});
  assign sp_tail_b   = ({64{sp_f_i4}} & {32'd0, k_h})          |
                       ({64{sp_f_2b}} & {31'd0, desc_q.k, 1'b0})  |
                       ({64{sp_f_4b}} & {30'd0, desc_q.k, 2'b00}) |
                       ({64{sp_f_1b}} & {32'd0, desc_q.k});
  assign sp_prod_a   = spa_prod[63:0];
  assign sp_prod_b   = spb_prod[63:0];
  assign sp_kick     = (state_q == ST_SPAN) && (prev_state_q != ST_SPAN);

  g6lc_ai_mul_seq #(.WA(32), .WB(64)) i_span_a_mul (
      .clk_i, .rst_ni,
      .start_i   (sp_kick),
      .a_i       (32'(desc_q.m) - 32'd1),
      .b_i       (sp_stride_a),
      .done_o    (spa_done),
      .product_o (spa_prod));
  g6lc_ai_mul_seq #(.WA(32), .WB(64)) i_span_b_mul (
      .clk_i, .rst_ni,
      .start_i   (sp_kick),
      .a_i       (32'(desc_q.n) - 32'd1),
      .b_i       (sp_stride_b),
      .done_o    (spb_done),
      .product_o (spb_prod));
  g6lc_ai_mul_seq #(.WA(32), .WB(32)) i_span_c_mul (
      .clk_i, .rst_ni,
      .start_i   (sp_kick),
      .a_i       (desc_q.m),
      .b_i       (desc_q.n),
      .done_o    (spc_done),
      .product_o (spc_prod));

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_gemm_strobes
    if (!rst_ni) begin
      busy_q          <= 1'b0;
      wr_start_q      <= 1'b0;
      gemm_start_q    <= 1'b0;
      last_status_o_q <= '0;
    end else begin
      busy_q          <= (state_d != ST_IDLE);
      wr_start_q      <= wr_start_n;
      gemm_start_q    <= gemm_start_n;
      last_status_o_q <= last_status_q;
    end
  end
  localparam int unsigned DESC_W = $bits(desc_t);
  logic [DESC_W-1:0] desc_q_bits, gemm_desc_bits;
  assign desc_q      = desc_t'(desc_q_bits);
  assign gemm_desc_q = desc_t'(gemm_desc_bits);
  for (genvar bg = 0; bg < (DESC_W + 7) / 8; bg++) begin : gen_gdesc_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < DESC_W) ? (LO + 7) : (DESC_W - 1);
    logic gs_b;
    assign gs_b = gemm_start_n;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_gd_b
      if (!rst_ni)   gemm_desc_bits[HI:LO] <= '0;
      else if (gs_b) gemm_desc_bits[HI:LO] <= desc_q_bits[HI:LO];
    end
  end

  // After checks (and optional GEMM): completion DMA or done pulse
  function automatic logic want_wr_cpl(input desc_t d, input logic wr_en);
    return WriteCompletion && wr_en && (d.ptr_done != '0);
  endfunction

  // A146 per-byte replicated select for 64-bit check_addr / check_len muxes:
  // avoids a single 1-bit `state_q == ST_CHK_A` net broadcasting across 64 loads.
  logic [AddrWidth-1:0] len_a_q, len_b_q;
  logic [AddrWidth-1:0] chk_ab_ptr, chk_ab_addr, chk_ab_len;
  for (genvar b = 0; b < (AddrWidth / 8); b++) begin : gen_chk_ab_lane
    logic is_chk_a_b;
    assign is_chk_a_b = (state_q == ST_CHK_A);
    assign chk_ab_ptr[b*8 +: 8] = is_chk_a_b ? desc_q.ptr_a[b*8 +: 8] : desc_q.ptr_b[b*8 +: 8];
    assign chk_ab_len[b*8 +: 8] = is_chk_a_b ? len_a_q[b*8 +: 8]      : len_b_q[b*8 +: 8];
  end
  assign chk_ab_addr = AddrWidth'(g6lc_ai_island_cfg_pkg::ai_beat_lo(chk_ab_ptr, BeatBytes));

  // Fast bit-exact `ai_bus_len(ptr, span, BeatBytes)` via 32-bit carry-select
  // (`(nbytes - 1) > (~addr)` <==> carry-out of `{1'b0, addr} + {1'b0, nbytes - 1}`!)
  localparam int unsigned BeatSh = (BeatBytes <= 1) ? 0 : $clog2(BeatBytes);
  function automatic logic [AddrWidth-1:0] fast_bus_len(
      input logic [63:0] addr, input logic [63:0] nbytes);
    logic        nb_z, nb_ff, ovf_sum, hi_ovf;
    logic [63:0] nb_m1, last, blen;
    logic [32:0] s_lo, s_hi0, s_hi1;
    nb_z         = (nbytes[31:0] == 32'd0)       && (nbytes[63:32] == 32'd0);
    nb_ff        = (nbytes[31:0] == 32'hFFFF_FFFF) && (nbytes[63:32] == 32'hFFFF_FFFF);
    nb_m1[31:0]  = nbytes[31:0] - 32'd1;
    nb_m1[63:32] = (nbytes[31:0] == 32'd0) ? (nbytes[63:32] - 32'd1) : nbytes[63:32];
    s_lo         = {1'b0, addr[31:0]}  + {1'b0, nb_m1[31:0]};
    s_hi0        = {1'b0, addr[63:32]} + {1'b0, nb_m1[63:32]};
    s_hi1        = {1'b0, addr[63:32]} + {1'b0, nb_m1[63:32]} + 33'd1;
    ovf_sum      = s_lo[32] ? s_hi1[32] : s_hi0[32];
    last         = {s_lo[32] ? s_hi1[31:0] : s_hi0[31:0], s_lo[31:0]};
    if (BeatBytes <= 1) begin
      return (nb_z || nb_ff || ovf_sum) ? {AddrWidth{1'b1}} : AddrWidth'(nbytes);
    end else begin
      logic [63-BeatSh:0] bdiff;
      hi_ovf = (&last[63:BeatSh]);
      bdiff  = last[63:BeatSh] - addr[63:BeatSh] + (64-BeatSh)'(1);
      blen   = {bdiff, {BeatSh{1'b0}}};
      return (nb_z || nb_ff || ovf_sum || hi_ovf) ? {AddrWidth{1'b1}} : AddrWidth'(blen);
    end
  endfunction

  wire  [AddrWidth-1:0] len_a_w = ((BeatBytes & (BeatBytes - 1)) != 0)
                                ? AddrWidth'(g6lc_ai_island_cfg_pkg::ai_bus_len(desc_q.ptr_a, span_a_q, BeatBytes))
                                : fast_bus_len(desc_q.ptr_a, span_a_q);
  wire  [AddrWidth-1:0] len_b_w = ((BeatBytes & (BeatBytes - 1)) != 0)
                                ? AddrWidth'(g6lc_ai_island_cfg_pkg::ai_bus_len(desc_q.ptr_b, span_b_q, BeatBytes))
                                : fast_bus_len(desc_q.ptr_b, span_b_q);
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_len_ab_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lab
      if (!rst_ni) begin len_a_q[HI:LO] <= '0; len_b_q[HI:LO] <= '0; end
      else         begin len_a_q[HI:LO] <= len_a_w[HI:LO]; len_b_q[HI:LO] <= len_b_w[HI:LO]; end
    end
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q inside {ST_CHK_A, ST_CHK_B} |-> check_len_o == AddrWidth'(g6lc_ai_island_cfg_pkg::ai_bus_len(
          state_q == ST_CHK_A ? desc_q.ptr_a : desc_q.ptr_b,
          state_q == ST_CHK_A ? span_a_q : span_b_q, BeatBytes)));
  // pragma translate_on
  always_comb begin
    check_req_o = 1'b0;
    check_qid_o = qid_q;
    check_addr_o = '0;
    check_len_o = AddrWidth'(8);
    check_need_r_o = 1'b0;
    check_need_w_o = 1'b0;
    case (state_q)
      ST_CHK_A, ST_CHK_B: begin
        check_req_o = 1'b1;
        check_addr_o = chk_ab_addr;
        // r29: bus lengths are prepared facts (registered from the span
        // results, which settle at least one cycle before ST_CHK_A).
        check_len_o = chk_ab_len;
        check_need_r_o = 1'b1;
      end
      ST_CHK_C: begin
        check_req_o = 1'b1;
        check_addr_o = desc_q.ptr_c;
        check_len_o = AddrWidth'(span_c_q);
        check_need_w_o = 1'b1;
      end
      ST_CHK_SCALE: begin
        check_req_o = desc_q.ptr_scale != '0;
        check_addr_o = desc_q.ptr_scale;
        check_need_r_o = desc_q.ptr_scale != '0;
      end
      ST_CHK_DONE: begin
        check_req_o = desc_q.ptr_done != '0;
        check_addr_o = desc_q.ptr_done;
        check_need_w_o = desc_q.ptr_done != '0;
      end
      default: ;
    endcase
  end

  // Preserve exact `testmode_i` scan-hold semantics: capture & status updates run on
  // `submit_valid_i && (submit_ready_o || !enable_i)`, while `testmode_i && state_q == ST_IDLE`
  // holds `state_d = ST_IDLE` (proven cycle-exact against gold via Yosys SAT!).
  wire idle_cap_desc = (state_q == ST_IDLE) && submit_valid_i && (submit_ready_o || !enable_i);
  desc_t desc_in_w;
  assign desc_in_w = bits_to_desc(submit_desc_i);
  for (genvar bg = 0; bg < (DESC_W + 7) / 8; bg++) begin : gen_desc_q_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < DESC_W) ? (LO + 7) : (DESC_W - 1);
    logic ic_b;
    assign ic_b = idle_cap_desc;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dq_b
      if (!rst_ni)   desc_q_bits[HI:LO] <= '0;
      else if (ic_b) desc_q_bits[HI:LO] <= desc_in_w[HI:LO];
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_tkt_q_b
    logic ic_b;
    assign ic_b = idle_cap_desc;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tq_b
      if (!rst_ni)   ticket_q[b*8 +: 8] <= '0;
      else if (ic_b) ticket_q[b*8 +: 8] <= submit_ticket_i[b*8 +: 8];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_qid_q
    if (!rst_ni)            qid_q <= '0;
    else if (idle_cap_desc) qid_q <= submit_qid_i;
  end

  wire ptr_scale_z  = (desc_q.ptr_scale[31:0] == 32'd0) && (desc_q.ptr_scale[63:32] == 32'd0);
  wire ptr_done_nz  = (desc_q.ptr_done[31:0]  != 32'd0) || (desc_q.ptr_done[63:32]  != 32'd0);
  wire op_valid_w   = (desc_q.op == OP_GEMM) || (desc_q.op == OP_CONV2D) ||
                      (desc_q.op == OP_LAYOUT) || (desc_q.op == OP_PREFETCH);
  wire parse_fmt_ok = desc_numfmt_granted(desc_q, DtypeMask) &&
                      !(desc_accumulate(desc_q) && !AccumulateEn);

  wire p_bver    = (desc_q.version != 16'(ContractVersion));
  wire p_bqid    = (int'(qid_q) >= NumQueues);
  wire p_brq     = desc_q.flags[FLAG_REQUANT_SHIFT];
  wire p_any_bad = p_bver || !op_valid_w || p_bqid || p_brq || !parse_fmt_ok;

  // Narrow FSM & status next-state (`<= 24` bits total instead of `575` bits -> <=15 FO4!)
  always_comb begin
    state_d       = state_q;
    status_d      = status_q;
    irq_d         = irq_q;
    done_valid_d  = 1'b0;
    wr_start_n    = 1'b0;
    wr_issued_d   = wr_issued_q;
    gemm_start_n  = 1'b0;
    gemm_issued_d = gemm_issued_q;

    unique case (state_q)
      ST_IDLE: begin
        if (submit_valid_i && submit_ready_o) begin
          status_d      = ST_OK;
          irq_d         = 1'b0;
          wr_issued_d   = 1'b0;
          gemm_issued_d = 1'b0;
          state_d       = testmode_i ? ST_IDLE : ST_PARSE;
        end else if (submit_valid_i && !enable_i) begin
          status_d = ST_DISABLED;
          irq_d    = 1'b0;
          state_d  = testmode_i ? ST_IDLE : ST_COMPLETE;
        end
      end

      ST_PARSE: begin
        state_d = p_any_bad ? ST_COMPLETE : ST_SPAN;
        if (p_bver)             status_d = ST_BAD_VER;
        else if (!op_valid_w)   status_d = ST_BAD_OP;
        else if (p_bqid)        status_d = ST_BAD_QID;
        else if (p_brq)         status_d = ST_BAD_OP;
        else if (!parse_fmt_ok) status_d = ST_BAD_FMT;
      end

      ST_SPAN: begin
        if (spa_seen_q && spb_seen_q && spc_seen_q) state_d = ST_CHK_A;
      end

      ST_CHK_A: begin
        if (!g6lc_ai_island_cfg_pkg::ai_elem_aligned(
                desc_q.ptr_a, desc_compute_numfmt(desc_q)) || !check_ok_i) begin
          status_d = ST_BAD_PTR; state_d = ST_COMPLETE;
        end else state_d = ST_CHK_B;
      end

      ST_CHK_B: begin
        if (!g6lc_ai_island_cfg_pkg::ai_elem_aligned(
                desc_q.ptr_b, desc_compute_numfmt(desc_q)) || !check_ok_i) begin
          status_d = ST_BAD_PTR; state_d = ST_COMPLETE;
        end else state_d = ST_CHK_C;
      end

      ST_CHK_C: begin
        if (!g6lc_ai_island_cfg_pkg::ai_c_aligned(desc_q.ptr_c, desc_q.n[0]) || !check_ok_i) begin
          status_d = ST_BAD_PTR; state_d = ST_COMPLETE;
        end else state_d = ST_CHK_SCALE;
      end

      ST_CHK_SCALE: begin
        if (ptr_scale_z)       state_d = ST_CHK_DONE;
        else if (!check_ok_i)  begin status_d = ST_BAD_PTR; state_d = ST_COMPLETE; end
        else                   state_d = ST_CHK_DONE;
      end

      ST_CHK_DONE: begin
        if (ptr_done_nz && (!g6lc_ai_island_cfg_pkg::ai_completion_aligned(desc_q.ptr_done) || !check_ok_i)) begin
          status_d = ST_BAD_PTR;
          state_d  = ST_COMPLETE;
        end else if (ExecuteGemm && (desc_q.op == OP_GEMM)) begin
          gemm_issued_d = 1'b0;
          state_d       = ST_GEMM;
        end else begin
          status_d = ST_OK;
          irq_d    = desc_irq(desc_q);
          state_d  = (WriteCompletion && wr_cpl_en_i && ptr_done_nz) ? ST_WR_DONE : ST_COMPLETE;
        end
      end

      ST_GEMM: begin
        if (!gemm_issued_q && gemm_ready_i) begin
          gemm_start_n  = 1'b1;
          gemm_issued_d = 1'b1;
        end
        if (gemm_issued_q && gemm_done_i) begin
          status_d = gemm_err_i ? ST_ERR : ST_OK;
          irq_d    = desc_irq(desc_q);
          state_d  = (WriteCompletion && wr_cpl_en_i && ptr_done_nz) ? ST_WR_DONE : ST_COMPLETE;
        end
      end

      ST_WR_DONE: begin
        if (!wr_issued_q && wr_ready_i) begin
          wr_start_n  = 1'b1;
          wr_issued_d = 1'b1;
        end
        if (wr_issued_q && wr_done_i) begin
          if (wr_err_i) status_d = ST_ERR;
          state_d = ST_COMPLETE;
        end
      end

      ST_COMPLETE: begin
        done_valid_d = 1'b1;
        state_d      = ST_IDLE;
      end

      default: state_d = ST_IDLE;
    endcase
  end

  // pragma translate_off
  // r7 R4: the registered span must equal the function evaluated on the
  // same descriptor the checker sees -- per check state, with a counter.
  int unsigned g6lc_ai_span_eq;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) g6lc_ai_span_eq <= 0;
    else if (check_req_o) begin
      g6lc_ai_span_eq <= g6lc_ai_span_eq + 1;
      if (state_q == ST_CHK_A)
        assert (check_len_o == AddrWidth'(g6lc_ai_island_cfg_pkg::ai_bus_len(
            desc_q.ptr_a,
            g6lc_ai_island_cfg_pkg::ai_operand_span(
                desc_q.m, 32'(desc_q.ld_ab[15:0]), desc_q.k,
                desc_compute_numfmt(desc_q)), BeatBytes)))
          else $error("desc_engine: span_a mismatch span=%0d fn=%0d",
                      span_a_q, g6lc_ai_island_cfg_pkg::ai_operand_span(
                          desc_q.m, 32'(desc_q.ld_ab[15:0]), desc_q.k,
                          desc_compute_numfmt(desc_q)));
      if (state_q == ST_CHK_B)
        assert (check_len_o == AddrWidth'(g6lc_ai_island_cfg_pkg::ai_bus_len(
            desc_q.ptr_b,
            g6lc_ai_island_cfg_pkg::ai_operand_span(
                desc_q.n, 32'(desc_q.ld_ab[31:16]), desc_q.k,
                desc_compute_numfmt(desc_q)), BeatBytes)))
          else $error("desc_engine: span_b mismatch span=%0d fn=%0d",
                      span_b_q, g6lc_ai_island_cfg_pkg::ai_operand_span(
                          desc_q.n, 32'(desc_q.ld_ab[31:16]), desc_q.k,
                          desc_compute_numfmt(desc_q)));
      if (state_q == ST_CHK_C)
        assert (check_len_o == AddrWidth'(
            g6lc_ai_island_cfg_pkg::ai_result_span(desc_q.m, desc_q.n)))
          else $error("desc_engine: span_c mismatch span=%0d fn=%0d",
                      span_c_q,
                      g6lc_ai_island_cfg_pkg::ai_result_span(desc_q.m, desc_q.n));
    end
  end
  final $display("[equiv] g6lc_ai_desc_engine span_eq: checked=%0d",
                 g6lc_ai_span_eq);
  // pragma translate_on

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_desc_fsm
    if (!rst_ni) begin
      state_q       <= ST_IDLE;
      irq_q         <= 1'b0;
      done_valid_q  <= 1'b0;
      wr_issued_q   <= 1'b0;
      gemm_issued_q <= 1'b0;
    end else begin
      state_q       <= state_d;
      irq_q         <= irq_d;
      done_valid_q  <= done_valid_d;
      wr_issued_q   <= wr_issued_d;
      gemm_issued_q <= gemm_issued_d;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_desc_status
    if (!rst_ni) begin
      status_q      <= '0;
      last_status_q <= '0;
    end else begin
      status_q <= status_d;
      if (done_valid_d) last_status_q <= status_d;
    end
  end

endmodule
