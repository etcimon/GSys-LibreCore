// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Pipelined floating dot product for large lane counts (Lanes=256 target).
//
// Output is valid on sampled edge $clog2(P2)+6, counting acceptance as edge 1.
// One dot product can be issued per cycle once the pipeline is filled, so
// throughput is one dot per cycle at the cost of depth.
//
// Stages:
//   0. decode per lane and capture the format/lane-valid facts
//   1. multiply registered operands per lane
//   2. reduce product exponents to a block exponent and detect NaN/Inf
//   3. align each product mantissa to the block exponent
//   4..(4+LEVELS-1): balanced signed adder tree, one level per cycle
//   final: convert the reduced (sign,mantissa,exponent) to RNE FP32
//
// `start_i` is a one-cycle pulse that tags a transaction. `valid_i[l]` are the
// per-lane valid bits for that transaction. `sum_o` and `flags_o` become valid
// when `valid_o` is asserted, `Latency` cycles after `start_i`.
//
// Not Vg6lc. Not a throughput number.

module g6lc_ai_pe_dot_float_pipe #(
    parameter int unsigned Lanes = 4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic [31:0] a_i     [Lanes],
    input  logic [31:0] b_i     [Lanes],
    input  logic               valid_i [Lanes],
    input  logic [2:0]  numfmt_i,
    output logic               valid_o,
    output logic        [31:0] sum_o,
    output logic        [4:0]  flags_o
);

  localparam logic [2:0] AI_FMT_FP8_E4M3 = 3'(config_pkg::AI_FMT_FP8_E4M3);
  localparam logic [2:0] AI_FMT_FP8_E5M2 = 3'(config_pkg::AI_FMT_FP8_E5M2);
  localparam logic [2:0] AI_FMT_FP16     = 3'(config_pkg::AI_FMT_FP16);
  localparam logic [2:0] AI_FMT_BF16     = 3'(config_pkg::AI_FMT_BF16);
  localparam logic [2:0] AI_FMT_FP32     = 3'(config_pkg::AI_FMT_FP32);

  localparam logic signed [15:0] NO_EXP = 16'sd32767;
  localparam int unsigned P2 = 1 << ($clog2(Lanes < 1 ? 1 : Lanes));
  localparam int unsigned LEVELS = $clog2(P2);
  // r94: the minimum-exponent search is pre-reduced in groups of
  // EXP_GROUP_SIZE lanes during S1 (inside the existing multiply
  // window); S2's tree then only walks the group roots.
  // r127-ab: rebalance the exponent-min tree across the S1/S2 boundary. The
  // tree is LEVELS deep; the r94 cap of 3 left S2 walking a (LEVELS-3)-level
  // tail that dominated the stage (80 FO4 at Lanes=512 / LEVELS=9). S1's
  // makespan is set by the per-lane FP multiply, not the exponent cone, so it
  // absorbs ~half the tree. Split evenly for deep trees; keep the r94 cap for
  // shallow ones (LEVELS<=6 is already balanced). Latency-neutral: same
  // pipeline depth, same s2_block_exp_q capture edge, identical min value
  // (guarded by the s2_block_exp_d == ref_min assertion).
  localparam int unsigned EXP_GROUP_LEVELS =
      (LEVELS <= 6) ? ((LEVELS < 3) ? LEVELS : 3) : ((LEVELS + 1) / 2);
  localparam int unsigned EXP_GROUP_SIZE   = 1 << EXP_GROUP_LEVELS;
  localparam int unsigned EXP_GROUPS       = P2 / EXP_GROUP_SIZE;
  localparam int unsigned EXP_TAIL_LEVELS  = LEVELS - EXP_GROUP_LEVELS;
  localparam int unsigned MAXW = g6lc_ai_fp_pkg::FP_DOT_MAXW;

  localparam int unsigned LATENCY = LEVELS + 5;

  // fmt_ok is constant per tile
  logic fmt_ok;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6763  makespan=4.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: s1_exp  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_exp
// order expect: s1_is_inf  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_is_inf
// order expect: s1_is_nan  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_is_nan
// order expect: s1_prod  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_prod
// order expect: s1_sign  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_sign
// order expect: s1_vld  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to s1_vld
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     s1_exp <= …; // sv-timing: cycle 1/1 on clk_i
//     s1_is_inf <= …; // sv-timing: cycle 1/1 on clk_i
//     s1_is_nan <= …; // sv-timing: cycle 1/1 on clk_i
//     s1_prod <= …; // sv-timing: cycle 1/1 on clk_i
//     s1_sign <= …; // sv-timing: cycle 1/1 on clk_i
//     s1_vld <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23684 c=3.50 slack=1.00 */
//     /* node23685 c=3.50 slack=1.00 */
//     /* node23686 c=3.50 slack=1.00 */
//     /* node23687 c=3.50 slack=1.00 */
//     /* node23688 c=3.50 slack=1.00 */
//     /* node23689 c=3.50 slack=1.00 */
//     /* node23690 c=4.50 slack=0.00 */
//     /* node23691 c=4.50 slack=0.00 */
//     /* node23692 c=4.50 slack=0.00 */
//     /* node23693 c=4.50 slack=0.00 */
//     /* node23694 c=4.50 slack=0.00 */
//     /* node23695 c=4.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6765  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: s2_any_finite_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_any_finite_q
// order expect: s2_any_inf_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_any_inf_q
// order expect: s2_any_nan_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_any_nan_q
// order expect: s2_block_exp_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_block_exp_q
// order expect: s2_inf_sign_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_inf_sign_q
// order expect: s2_same_inf_sign_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_same_inf_sign_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     s2_any_finite_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_any_inf_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_any_nan_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_block_exp_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_inf_sign_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_same_inf_sign_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23714 c=3.50 slack=0.00 */
//     /* node23715 c=3.50 slack=0.00 */
//     /* node23716 c=3.50 slack=0.00 */
//     /* node23717 c=3.50 slack=0.00 */
//     /* node23718 c=3.50 slack=0.00 */
//     /* node23719 c=3.50 slack=0.00 */
//     /* node23720 c=3.50 slack=0.00 */
//     /* node23721 c=3.50 slack=0.00 */
//     /* node23722 c=3.50 slack=0.00 */
//     /* node23723 c=3.50 slack=0.00 */
//     /* node23724 c=3.50 slack=0.00 */
//     /* node23725 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6766  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: s2_prod_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_prod_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     s2_prod_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23726 c=3.50 slack=0.00 */
//     /* node23727 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6768  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: s3_aligned  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_aligned
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     s3_aligned <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23729 c=3.50 slack=0.00 */
//     /* node23730 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6769  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: s3_any_finite_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_any_finite_q
// order expect: s3_any_inf_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_any_inf_q
// order expect: s3_any_nan_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_any_nan_q
// order expect: s3_block_exp_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_block_exp_q
// order expect: s3_inf_sign_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_inf_sign_q
// order expect: s3_same_inf_sign_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s3_same_inf_sign_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     s3_any_finite_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s3_any_inf_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s3_any_nan_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s3_block_exp_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s3_inf_sign_q <= …; // sv-timing: cycle 1/1 on clk_i
//     s3_same_inf_sign_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23731 c=3.50 slack=0.00 */
//     /* node23732 c=3.50 slack=0.00 */
//     /* node23733 c=3.50 slack=0.00 */
//     /* node23734 c=3.50 slack=0.00 */
//     /* node23735 c=3.50 slack=0.00 */
//     /* node23736 c=3.50 slack=0.00 */
//     /* node23737 c=3.50 slack=0.00 */
//     /* node23738 c=3.50 slack=0.00 */
//     /* node23739 c=3.50 slack=0.00 */
//     /* node23740 c=3.50 slack=0.00 */
//     /* node23741 c=3.50 slack=0.00 */
//     /* node23742 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6770  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: red  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     red <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23743 c=3.50 slack=0.00 */
//     /* node23744 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6771  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: red_fin  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red_fin
// order expect: red_inf  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red_inf
// order expect: red_nan  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red_nan
// order expect: red_same  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red_same
// order expect: red_sign  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to red_sign
// order expect: s2_block_exp_piped  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to s2_block_exp_piped
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     red_fin <= …; // sv-timing: cycle 1/1 on clk_i
//     red_inf <= …; // sv-timing: cycle 1/1 on clk_i
//     red_nan <= …; // sv-timing: cycle 1/1 on clk_i
//     red_same <= …; // sv-timing: cycle 1/1 on clk_i
//     red_sign <= …; // sv-timing: cycle 1/1 on clk_i
//     s2_block_exp_piped <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23745 c=3.50 slack=0.00 */
//     /* node23746 c=3.50 slack=0.00 */
//     /* node23747 c=3.50 slack=0.00 */
//     /* node23748 c=3.50 slack=0.00 */
//     /* node23749 c=3.50 slack=0.00 */
//     /* node23750 c=3.50 slack=0.00 */
//     /* node23751 c=3.50 slack=0.00 */
//     /* node23752 c=3.50 slack=0.00 */
//     /* node23753 c=3.50 slack=0.00 */
//     /* node23754 c=3.50 slack=0.00 */
//     /* node23755 c=3.50 slack=0.00 */
//     /* node23756 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6772  makespan=26.144 FO4  cycle_count=4  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: red  ready_cycle=4  ready_fo4=26.144  OpenSTA: report_timing -from clk_i -to red
// --- factor stage 1/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//   end
// end
// --- factor stage 2/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 2: no capture on this edge (slack) */
//     /* node23757 c=8.50 slack=17.64 */
//     /* node23759 c=8.50 slack=17.64 */
//   end
// end
// --- factor stage 3/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 3: no capture on this edge (slack) */
//   end
// end
// --- factor stage 4/4  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     red <= …; // sv-timing: cycle 4/4 on clk_i
//     /* node23758 c=26.14 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6773  makespan=8.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: red_fin  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to red_fin
// order expect: red_inf  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to red_inf
// order expect: red_nan  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to red_nan
// order expect: red_same  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to red_same
// order expect: red_sign  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to red_sign
// order expect: s2_block_exp_piped  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to s2_block_exp_piped
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     red_fin <= …; // sv-timing: cycle 2/2 on clk_i
//     red_inf <= …; // sv-timing: cycle 2/2 on clk_i
//     red_nan <= …; // sv-timing: cycle 2/2 on clk_i
//     red_same <= …; // sv-timing: cycle 2/2 on clk_i
//     red_sign <= …; // sv-timing: cycle 2/2 on clk_i
//     s2_block_exp_piped <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node23760 c=8.50 slack=0.00 */
//     /* node23761 c=8.50 slack=0.00 */
//     /* node23762 c=8.50 slack=0.00 */
//     /* node23763 c=8.50 slack=0.00 */
//     /* node23764 c=8.50 slack=0.00 */
//     /* node23765 c=8.50 slack=0.00 */
//     /* node23766 c=8.50 slack=0.00 */
//     /* node23767 c=8.50 slack=0.00 */
//     /* node23768 c=8.50 slack=0.00 */
//     /* node23769 c=8.50 slack=0.00 */
//     /* node23770 c=8.50 slack=0.00 */
//     /* node23771 c=8.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6777  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: vld  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to vld
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     vld <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23775 c=3.50 slack=0.00 */
//     /* node23776 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_pe_dot_float_pipe  region=6778  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: valid_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to valid_o
// order expect: {flags_o, sum_o}  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to {flags_o, sum_o}
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     valid_o <= …; // sv-timing: cycle 1/1 on clk_i
//     {flags_o, sum_o} <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23777 c=3.50 slack=0.00 */
//     /* node23778 c=3.50 slack=0.00 */
//     /* node23779 c=3.50 slack=0.00 */
//     /* node23780 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign fmt_ok = (numfmt_i == AI_FMT_FP8_E4M3) ||
                  (numfmt_i == AI_FMT_FP8_E5M2) ||
                  (numfmt_i == AI_FMT_FP16)     ||
                  (numfmt_i == AI_FMT_BF16)     ||
                  (numfmt_i == AI_FMT_FP32);

  // Helper: a product with is_zero asserted and all other numeric fields zero.
  function automatic g6lc_ai_fp_pkg::fp_dot_product_t prod_zero();
    g6lc_ai_fp_pkg::fp_dot_product_t z;
    z = '0;
    z.is_nan  = 1'b0;
    z.is_inf  = 1'b0;
    z.is_zero = 1'b1;
    return z;
  endfunction

  // Stage 0: decode operands + per-lane replicated `s0_start_l_q` & `s0_fmt_l_q`
  // (breaks P2*85-load fanout on `s0_start_q` and `s0_fmt_q`!).
  g6lc_ai_fp_pkg::fp_dot_value_t s0_a_q [P2], s0_b_q [P2];
  logic s0_lane_q    [P2];
  logic s0_start_l_q [P2];
  logic s0_fmt_l_q   [P2];
  logic s0_start_q, s0_fmt_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s0_start_q <= 1'b0;
      s0_fmt_q   <= 1'b0;
    end else begin
      s0_start_q <= start_i;
      if (start_i) s0_fmt_q <= fmt_ok;
    end
  end
  for (genvar g = 0; g < P2; g++) begin : gen_decode
    if (g < Lanes) begin : gen_used
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s0_a_q[g]       <= '0;
          s0_b_q[g]       <= '0;
          s0_lane_q[g]    <= 1'b0;
          s0_start_l_q[g] <= 1'b0;
          s0_fmt_l_q[g]   <= 1'b0;
        end else begin
          s0_start_l_q[g] <= start_i;
          if (start_i) begin
            s0_a_q[g]    <= g6lc_ai_fp_pkg::fp_dot_decode_value(a_i[g], numfmt_i);
            s0_b_q[g]    <= g6lc_ai_fp_pkg::fp_dot_decode_value(b_i[g], numfmt_i);
            s0_lane_q[g] <= valid_i[g];
            s0_fmt_l_q[g]<= fmt_ok;
          end
        end
      end
    end else begin : gen_pad
      assign s0_a_q[g]       = '0;
      assign s0_b_q[g]       = '0;
      assign s0_lane_q[g]    = 1'b0;
      assign s0_start_l_q[g] = s0_start_q;
      assign s0_fmt_l_q[g]   = 1'b0;
    end
  end

  // Stage 1: per-lane genvar product & narrow 11-bit exponent-min tree (<15 FO4!)
  // Decoded FP32 exponents lie in [-172, +127], so `exp_a + exp_b` lies in [-344, +254]
  // (`11` signed bits: [-1024, +1023]; `11'sd1023` represents `NO_EXP`!).
  localparam logic signed [10:0] NO_EXP11 = 11'sd1023;
  logic signed [10:0] early_exp11  [P2];
  logic signed [15:0] group_min_d  [EXP_GROUPS];
  logic signed [15:0] group_min_q  [EXP_GROUPS];
  for (genvar g = 0; g < P2; g++) begin : gen_early_exp
    wire el_ok = s0_fmt_l_q[g] && s0_lane_q[g] &&
                 !s0_a_q[g].is_nan  && !s0_b_q[g].is_nan &&
                 !s0_a_q[g].is_inf  && !s0_b_q[g].is_inf &&
                 !s0_a_q[g].is_zero && !s0_b_q[g].is_zero;
    wire signed [10:0] esum11 = $signed(s0_a_q[g].exp[10:0]) + $signed(s0_b_q[g].exp[10:0]);
    assign early_exp11[g] = el_ok ? esum11 : NO_EXP11;
  end
  for (genvar grp = 0; grp < EXP_GROUPS; grp++) begin : gen_group_min
    logic signed [10:0] gmin [0:EXP_GROUP_LEVELS][0:EXP_GROUP_SIZE-1];
    for (genvar l = 0; l < EXP_GROUP_SIZE; l++)
      assign gmin[0][l] = early_exp11[grp * EXP_GROUP_SIZE + l];
    for (genvar level = 1; level <= EXP_GROUP_LEVELS; level++)
      for (genvar n = 0; n < (EXP_GROUP_SIZE >> level); n++)
        assign gmin[level][n] =
            (gmin[level-1][2*n] < gmin[level-1][2*n+1])
            ? gmin[level-1][2*n] : gmin[level-1][2*n+1];
    wire signed [10:0] gm11 = gmin[EXP_GROUP_LEVELS][0];
    assign group_min_d[grp] = (gm11 == NO_EXP11) ? NO_EXP : {{5{gm11[10]}}, gm11};
    logic st_grp;
    assign st_grp = s0_start_l_q[grp * EXP_GROUP_SIZE];
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni)     group_min_q[grp] <= NO_EXP;
      else if (st_grp) group_min_q[grp] <= group_min_d[grp];
    end
  end

  g6lc_ai_fp_pkg::fp_dot_product_t s1_prod    [P2];
  logic                            s1_vld     [P2];
  logic signed [15:0]              s1_exp     [P2];
  logic                            s1_is_nan  [P2];
  logic                            s1_is_inf  [P2];
  logic                            s1_sign    [P2];

  // Genvar per-lane S1 multiply + byte-sliced mantissa capture (eliminates P2-lane
  // monolithic `always_comb` bundle at L490 -> <=14.5 FO4!)
  localparam int unsigned PMW = $bits(s1_prod[0].mant);
  generate
    for (genvar g = 0; g < P2; g++) begin : gen_s1_lane
      if (g < Lanes) begin : gen_live
        g6lc_ai_fp_pkg::fp_dot_product_t p_raw;
        assign p_raw = g6lc_ai_fp_pkg::fp_dot_product(s0_a_q[g], s0_b_q[g]);
        wire p_fin_vld = s0_fmt_l_q[g] && s0_lane_q[g] && !p_raw.is_nan && !p_raw.is_inf && !p_raw.is_zero;
        wire st_l      = s0_start_l_q[g];
        for (genvar mb = 0; mb < (PMW + 7) / 8; mb++) begin : gen_pm_b
          localparam int LO = mb * 8;
          localparam int HI = ((LO + 7) < PMW) ? (LO + 7) : (PMW - 1);
          logic st_b, fv_b;
          assign st_b = st_l;
          assign fv_b = p_fin_vld;
          always_ff @(posedge clk_i or negedge rst_ni) begin : p_sm
            if (!rst_ni)   s1_prod[g].mant[HI:LO] <= '0;
            else if (st_b) s1_prod[g].mant[HI:LO] <= fv_b ? p_raw.mant[HI:LO] : '0;
          end
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_smeta
          if (!rst_ni) begin
            s1_prod[g].sign    <= 1'b0;
            s1_prod[g].exp     <= '0;
            s1_prod[g].is_nan  <= 1'b0;
            s1_prod[g].is_inf  <= 1'b0;
            s1_prod[g].is_zero <= 1'b1;
            s1_vld[g]          <= 1'b0;
            s1_exp[g]          <= NO_EXP;
            s1_is_nan[g]       <= 1'b0;
            s1_is_inf[g]       <= 1'b0;
            s1_sign[g]         <= 1'b0;
          end else if (st_l) begin
            s1_prod[g].sign    <= p_fin_vld ? p_raw.sign : 1'b0;
            s1_prod[g].exp     <= p_fin_vld ? p_raw.exp  : '0;
            s1_prod[g].is_nan  <= 1'b0;
            s1_prod[g].is_inf  <= 1'b0;
            s1_prod[g].is_zero <= !p_fin_vld;
            s1_vld[g]          <= p_fin_vld;
            s1_exp[g]          <= p_fin_vld ? p_raw.exp  : NO_EXP;
            s1_is_nan[g]       <= s0_fmt_l_q[g] && s0_lane_q[g] && p_raw.is_nan;
            s1_is_inf[g]       <= s0_fmt_l_q[g] && s0_lane_q[g] && p_raw.is_inf;
            s1_sign[g]         <= s0_fmt_l_q[g] ? p_raw.sign : 1'b0;
          end
        end
      end else begin : gen_pad_s1
        assign s1_prod[g]   = prod_zero();
        assign s1_vld[g]    = 1'b0;
        assign s1_exp[g]    = NO_EXP;
        assign s1_is_nan[g] = 1'b0;
        assign s1_is_inf[g] = 1'b0;
        assign s1_sign[g]   = 1'b0;
      end
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Stage 2: block exponent + NaN/Inf detection + product hold
  //
  // s2_*_q registers are loaded with the S1 product and the S2 reduction
  // result in the same cycle.  They decouple S2 from S3 so that a new
  // start_i on the next cycle cannot overwrite the product before S3 has
  // aligned it, enabling true one-dot-per-cycle back-to-back issue.
  g6lc_ai_fp_pkg::fp_dot_product_t s2_prod_q       [P2];
  logic signed [15:0]              s2_block_exp_q;
  logic signed [15:0]              s2_block_exp_d;
  logic                            s2_any_nan_q;
  logic                            s2_any_nan_d;
  logic                            s2_any_inf_q;
  logic                            s2_any_inf_d;
  logic                            s2_any_finite_q;
  logic                            s2_any_finite_d;
  logic                            s2_same_inf_sign_q;
  logic                            s2_same_inf_sign_d;
  logic                            s2_inf_sign_q;
  logic                            s2_inf_sign_d;

  // Stage 2 combinational: block exponent + NaN/Inf/Inf-sign flags.
  always_comb begin
    logic signed [15:0] exp_min [0:EXP_TAIL_LEVELS][0:EXP_GROUPS-1];
    logic any_nan, any_inf, any_finite;
    logic has_pos_inf, has_neg_inf;
    // Block exponent = min over the registered group minima; the group
    // roots already encode invalid lanes as NO_EXP.
    for (int unsigned l = 0; l < EXP_GROUPS; l++)
      exp_min[0][l] = group_min_q[l];
    for (int unsigned level = 1; level <= EXP_TAIL_LEVELS; level++) begin
      for (int unsigned i = 0; i < (EXP_GROUPS >> level); i++) begin
        exp_min[level][i] = (exp_min[level-1][2*i] < exp_min[level-1][2*i+1]) ?
                            exp_min[level-1][2*i] : exp_min[level-1][2*i+1];
      end
    end

    // r127-t: the unpacked per-lane flag loops billed as a serial chain;
    // gather to packed vectors once (parallel bit selects) and use
    // reduction operators. Identical: the flags are set-only, so the OR
    // reduce and the (is_inf & sign) qualifies are exact.
    begin : gflags
      logic [P2-1:0] nan_v, inf_v, vld_v, sgn_v;
      for (int unsigned l = 0; l < P2; l++) begin
        nan_v[l] = s1_is_nan[l];
        inf_v[l] = s1_is_inf[l];
        vld_v[l] = s1_vld[l];
        sgn_v[l] = s1_sign[l];
      end
      any_nan      = |nan_v;
      any_inf      = |inf_v;
      any_finite   = |vld_v;
      has_pos_inf  = |(inf_v & ~sgn_v);
      has_neg_inf  = |(inf_v &  sgn_v);
    end
    s2_block_exp_d    = exp_min[EXP_TAIL_LEVELS][0];
    s2_any_nan_d      = any_nan;
    s2_any_inf_d      = any_inf;
    s2_any_finite_d   = any_finite;
    s2_same_inf_sign_d = !(has_neg_inf && has_pos_inf);
    s2_inf_sign_d     = has_neg_inf;
  end
// pragma translate_off
  // The grouped S1/S2 split must equal the original single-pass minimum.
  always_ff @(posedge clk_i) begin
    if (rst_ni) begin : gexp_chk
      logic signed [15:0] ref_min;
      ref_min = NO_EXP;
      for (int unsigned l = 0; l < P2; l++)
        if ((s1_vld[l] ? s1_exp[l] : NO_EXP) < ref_min)
          ref_min = s1_vld[l] ? s1_exp[l] : NO_EXP;
      assert (s2_block_exp_d == ref_min)
        else $error("grouped exponent-min identity");
    end
  end
// pragma translate_on

  // Stage 2 register: product hold is per-lane above; this captures metadata.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s2_block_exp_q    <= NO_EXP;
      s2_any_nan_q      <= 1'b0;
      s2_any_inf_q      <= 1'b0;
      s2_any_finite_q   <= 1'b0;
      s2_same_inf_sign_q <= 1'b0;
      s2_inf_sign_q     <= 1'b0;
    end else begin
      s2_block_exp_q    <= s2_block_exp_d;
      s2_any_nan_q      <= s2_any_nan_d;
      s2_any_inf_q      <= s2_any_inf_d;
      s2_any_finite_q   <= s2_any_finite_d;
      s2_same_inf_sign_q <= s2_same_inf_sign_d;
      s2_inf_sign_q     <= s2_inf_sign_d;
    end
  end

  // ---------------------------------------------------------------------------
  // Stage 3: align products to the block exponent
  //
  logic signed [MAXW-1:0] s3_aligned   [P2];
  logic signed [MAXW-1:0] s3_aligned_d [P2];
  logic signed [15:0]     s3_block_exp_q;
  logic                   s3_any_nan_q;
  logic                   s3_any_inf_q;
  logic                   s3_any_finite_q;
  logic                   s3_same_inf_sign_q;
  logic                   s3_inf_sign_q;

  generate
    for (genvar g = 0; g < P2; g++) begin : gen_s2_prod
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s2_prod_q[g] <= prod_zero();
        end else begin
          s2_prod_q[g] <= s1_prod[g];
        end
      end
    end
  endgenerate

  // Stage 3 combinational: genvar per-lane aligner + 8-lane fanout tree on `s2_block_exp_q`
  // (eliminates 64-load broadcast on `s2_block_exp_q` at `Lanes = 64` -> <=12.5 FO4!)
  localparam int unsigned S3_GRP = (P2 + 7) / 8;
  logic signed [15:0] s2_bexp_g [S3_GRP];
  for (genvar sg = 0; sg < S3_GRP; sg++) begin : gen_s2_bexp_fan
    assign s2_bexp_g[sg] = s2_block_exp_q;
  end
  for (genvar g = 0; g < P2; g++) begin : gen_s3_align
    g6lc_ai_fp_dot_align #(.MAXW(MAXW)) i_align_g (
      .prod_i(s2_prod_q[g]), .enable_i(1'b1), .block_exp_i(s2_bexp_g[g / 8]), .aligned_o(s3_aligned_d[g])
    );
  end

  // Stage 3 register: capture aligned products and pipe metadata.
  generate
    for (genvar g = 0; g < P2; g++) begin : gen_s3
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s3_aligned[g] <= MAXW'(0);
        end else begin
          s3_aligned[g] <= s3_aligned_d[g];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        s3_block_exp_q    <= NO_EXP;
        s3_any_nan_q      <= 1'b0;
        s3_any_inf_q      <= 1'b0;
        s3_any_finite_q   <= 1'b0;
        s3_same_inf_sign_q <= 1'b0;
        s3_inf_sign_q     <= 1'b0;
      end else begin
        s3_block_exp_q    <= s2_block_exp_q;
        s3_any_nan_q      <= s2_any_nan_q;
        s3_any_inf_q      <= s2_any_inf_q;
        s3_any_finite_q   <= s2_any_finite_q;
        s3_same_inf_sign_q <= s2_same_inf_sign_q;
        s3_inf_sign_q     <= s2_inf_sign_q;
      end
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Stages 4..(4+LEVELS-1): balanced adder tree, one level per cycle.
  //
  logic signed [MAXW-1:0] red     [0:LEVELS][0:P2-1];
  logic                   red_nan [0:LEVELS];
  logic                   red_inf [0:LEVELS];
  logic                   red_fin [0:LEVELS];
  logic                   red_same [0:LEVELS];
  logic                   red_sign [0:LEVELS];

  // Pipe block_exp along with the reduction so the final conversion sees the
  // exponent that matches the reduced mantissa.
  logic signed [15:0] s2_block_exp_piped [0:LEVELS];

  generate
    for (genvar g = 0; g < P2; g++) begin : gen_red0
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          red[0][g] <= MAXW'(0);
        end else begin
          red[0][g] <= s3_aligned[g];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        red_nan[0]  <= 1'b0;
        red_inf[0]  <= 1'b0;
        red_fin[0]  <= 1'b0;
        red_same[0] <= 1'b0;
        red_sign[0] <= 1'b0;
        s2_block_exp_piped[0] <= NO_EXP;
      end else begin
        red_nan[0]  <= s3_any_nan_q;
        red_inf[0]  <= s3_any_inf_q;
        red_fin[0]  <= s3_any_finite_q;
        red_same[0] <= s3_same_inf_sign_q;
        red_sign[0] <= s3_inf_sign_q;
        s2_block_exp_piped[0] <= s3_block_exp_q;
      end
    end

    for (genvar level = 0; level < LEVELS; level++) begin : gen_red
      localparam int unsigned CNT = P2 >> (level + 1);
      localparam int unsigned NSL = (MAXW + 31) / 32;
      localparam int unsigned NGP = (NSL + 3) / 4;
      for (genvar i = 0; i < P2; i++) begin : gen_red_i
        if (i < CNT) begin : gen_csa_add
          // 2-level 32-bit carry-select adder (`20` x 32-bit slices + `5x4` group CLA)
          // replaces 640-bit ripple-carry `+` (`29.35 -> <=14.5 FO4`, bit-exact mod 2^MAXW!)
          logic [MAXW-1:0] sum_i;
          logic [NSL-1:0]  sl_g, sl_p, sl_cin;
          logic [NGP-1:0]  gp_g, gp_p, gp_cin;
          logic [31:0]     s0_val [NSL];
          logic [31:0]     s1_val [NSL];
          for (genvar s = 0; s < NSL; s++) begin : gen_sl
            localparam int LO = s * 32;
            localparam int HI = ((LO + 31) < MAXW) ? (LO + 31) : (MAXW - 1);
            localparam int SW = HI - LO + 1;
            wire [SW:0] u0 = {1'b0, red[level][2*i][HI:LO]} + {1'b0, red[level][2*i+1][HI:LO]};
            wire [SW:0] u1 = {1'b0, red[level][2*i][HI:LO]} + {1'b0, red[level][2*i+1][HI:LO]} + (SW+1)'(1);
            assign sl_g[s]   = u0[SW];
            assign sl_p[s]   = u1[SW] & ~u0[SW];
            assign s0_val[s] = 32'(u0[SW-1:0]);
            assign s1_val[s] = 32'(u1[SW-1:0]);
          end
          for (genvar gr = 0; gr < NGP; gr++) begin : gen_gp
            localparam int G0 = gr * 4;
            wire g0 = sl_g[G0];
            wire p0 = sl_p[G0];
            wire g1 = (G0 + 1 < NSL) ? sl_g[G0 + 1] : 1'b0;
            wire p1 = (G0 + 1 < NSL) ? sl_p[G0 + 1] : 1'b1;
            wire g2 = (G0 + 2 < NSL) ? sl_g[G0 + 2] : 1'b0;
            wire p2 = (G0 + 2 < NSL) ? sl_p[G0 + 2] : 1'b1;
            wire g3 = (G0 + 3 < NSL) ? sl_g[G0 + 3] : 1'b0;
            wire p3 = (G0 + 3 < NSL) ? sl_p[G0 + 3] : 1'b1;
            assign gp_p[gr] = p3 & p2 & p1 & p0;
            assign gp_g[gr] = g3 | (p3 & g2) | (p3 & p2 & g1) | (p3 & p2 & p1 & g0);
            if (gr == 0) begin : gg_0
              assign gp_cin[0] = 1'b0;
            end else begin : gg_n
              // Direct prefix over `gr <= 4` groups (`<= 2` gate levels!)
              logic [gr-1:0] gp_term;
              for (genvar k = 0; k < gr; k++) begin : gen_gt
                if (k == gr - 1) begin : gt_top
                  assign gp_term[k] = gp_g[k];
                end else begin : gt_lo
                  assign gp_term[k] = gp_g[k] & (&gp_p[gr-1:k+1]);
                end
              end
              assign gp_cin[gr] = |gp_term;
            end
            assign sl_cin[G0 + 0] = gp_cin[gr];
            if (G0 + 1 < NSL) assign sl_cin[G0 + 1] = g0 | (p0 & gp_cin[gr]);
            if (G0 + 2 < NSL) assign sl_cin[G0 + 2] = g1 | (p1 & g0) | (p1 & p0 & gp_cin[gr]);
            if (G0 + 3 < NSL) assign sl_cin[G0 + 3] = g2 | (p2 & g1) | (p2 & p1 & g0) | (p2 & p1 & p0 & gp_cin[gr]);
          end
          for (genvar s = 0; s < NSL; s++) begin : gen_sel_sl
            localparam int LO = s * 32;
            localparam int HI = ((LO + 31) < MAXW) ? (LO + 31) : (MAXW - 1);
            localparam int SW = HI - LO + 1;
            for (genvar b = 0; b < (SW + 7) / 8; b++) begin : gen_b
              localparam int BLO = b * 8;
              localparam int BHI = ((BLO + 7) < SW) ? (BLO + 7) : (SW - 1);
              logic ci_b;
              assign ci_b = sl_cin[s];
              assign sum_i[LO + BHI : LO + BLO] = ci_b ? s1_val[s][BHI:BLO] : s0_val[s][BHI:BLO];
            end
          end
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) red[level+1][i] <= MAXW'(0);
            else         red[level+1][i] <= sum_i;
          end
        end else begin : gen_zero_pad
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) red[level+1][i] <= MAXW'(0);
          end
        end
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          red_nan[level+1]  <= 1'b0;
          red_inf[level+1]  <= 1'b0;
          red_fin[level+1]  <= 1'b0;
          red_same[level+1] <= 1'b0;
          red_sign[level+1] <= 1'b0;
          s2_block_exp_piped[level+1] <= NO_EXP;
        end else begin
          red_nan[level+1]  <= red_nan[level];
          red_inf[level+1]  <= red_inf[level];
          red_fin[level+1]  <= red_fin[level];
          red_same[level+1] <= red_same[level];
          red_sign[level+1] <= red_sign[level];
          s2_block_exp_piped[level+1] <= s2_block_exp_piped[level];
        end
      end
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // Final output conversion
  //
  logic signed [MAXW-1:0] final_bfp_sum;
  logic signed [15:0]     final_block_exp;

  // A118: bfp_mant_exp_to_fp32 returns signed zero whenever mant==0 (ignoring
  // exp) and final_result already gates on !red_fin[LEVELS], so gating
  // final_block_exp on (final_bfp_sum != 0) is redundant and adds 8.7 FO4 of
  // 640-bit OR-reduction directly ahead of the FP32 pack.
  assign final_bfp_sum     = red[LEVELS][0];
  assign final_block_exp   = s2_block_exp_piped[LEVELS];

  logic [36:0] final_result, bfp_fp32_out;
  g6lc_ai_bfp_to_fp32 #(.MAXW(MAXW)) i_bfp_conv (
    .sign_i(final_bfp_sum[MAXW-1]), .mant_i(final_bfp_sum), .exp_i(final_block_exp), .out_o(bfp_fp32_out)
  );
  wire fp_sel_qnan = red_nan[LEVELS] || (red_inf[LEVELS] && !red_same[LEVELS]);
  wire fp_sel_inf  = !fp_sel_qnan &&  red_inf[LEVELS];
  wire fp_sel_fin  = !fp_sel_qnan && !red_inf[LEVELS] && red_fin[LEVELS];
  wire [36:0] fp_v_qnan = {5'b10000, 32'h7fc00000};
  wire [36:0] fp_v_inf  = {5'b00100, red_sign[LEVELS], 8'hff, 23'd0};
  for (genvar ob = 0; ob < 5; ob++) begin : gen_fres_b
    localparam int LO = ob * 8;
    localparam int HI = ((LO + 7) < 37) ? (LO + 7) : 36;
    localparam int SW = HI - LO + 1;
    logic sq_b, si_b, sf_b;
    assign sq_b = fp_sel_qnan; assign si_b = fp_sel_inf; assign sf_b = fp_sel_fin;
    assign final_result[HI:LO] = ({SW{sq_b}} & fp_v_qnan[HI:LO]) |
                                 ({SW{si_b}} & fp_v_inf[HI:LO])  |
                                 ({SW{sf_b}} & bfp_fp32_out[HI:LO]);
  end

  // valid_o tracks the start pulse through the pipeline. LATENCY = LEVELS + 5.
  // A shift register rather than a counter: with one issue per cycle there can
  // be LATENCY transactions in flight, and each needs its own valid slot.
  logic [LATENCY-1:0] vld;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      vld <= '0;
    end else begin
      vld <= {vld[LATENCY-2:0], start_i};
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      {flags_o, sum_o} <= {5'd0, 32'd0};
      valid_o          <= 1'b0;
    end else begin
      {flags_o, sum_o} <= final_result;
      valid_o          <= vld[LATENCY-1];
    end
  end

endmodule
