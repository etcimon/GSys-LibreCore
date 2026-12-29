// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Xg6lcai I1/I3-lite: INT8 GEMM over AXI with banked tc_sram tiles + PE array.
//
//   C[i,j] (i32) = sum_t A[i,t]*B[j,t]
//
// AI-X9 operand layout (descriptor ContractVersion 2):
//   A row-major   [m][k], lda strides i, contiguous along t
//   B **k-major** [n][k], ldb strides j, contiguous along t
//   C row-major   [m][n], ldc = n
//
// Both operands have the REDUCTION axis contiguous. That is what lets one
// traversal and one format-scaling rule serve both, and it is what makes a
// sub-byte format expressible: two INT4 elements packed in a byte must feed the
// same C[i,j] accumulator, so they must be consecutive t. Rationale and the
// rejected alternatives: architecture/ai-matrix/numeric-formats-datapath.md §8.
//
// Phases:
//   1) Load A → banked tile SRAM (bank = t % PeLanes)
//      Multi-byte unpack; AXI INCR burst (up to MaxBurstBeats) along the row.
//   2) Load B → banked tile SRAM (bank = t % PeLanes), identical traversal to
//      A with j as the row index. One beat spreads across PeLanes banks at one
//      address each, so the tile is 1R1W like A's.
//   3) MAC: PeLanes parallel products/cycle via g6lc_ai_pe_dot
//   4) Store C: one 8-byte pair (or one 4-byte tail) per W beat, placed at
//      addr % BytesPerBeat. On a 64-bit bus that lane is 0. A wider bus keeps
//      aw.size at 8 (or 4) bytes so the pair does not fill the beat.
//      Multi-beat INCR AW (up to MaxBurstBeats pair-beats) along a C row;
//      dual-bank combo read so each W is one cycle when PeLanes>=2.
//      I3: trail-store completed rows during MAC (stc_i < mac_i) so C AW/W
//      rides free AXI cycles; drain tail after last MAC row.
//
// C multi-banked (j % PeLanes). Beat packing parameterized by DataWidth.
// Bursts stay within a single A row (k), B row (k), or C row (n); never cross.
//
// Bounds: m,n,k ∈ [1, MaxM/MaxN/MaxK], or MaxDim when those are 0.
// (MaxAROut) hides inter-burst memory latency on A/B loads; one AW.

module g6lc_ai_gemm_seq #(
    parameter int unsigned AddrWidth = 64,
    parameter int unsigned DataWidth = 64,
    parameter int unsigned IdWidth   = 4,
    parameter int unsigned MaxDim    = 8,
    // 0 keeps the square MaxDim bound. The live island sets these apart
    // so 1024×128 and 512×256 fit without a 1024-cube.
    parameter int unsigned MaxM      = 0,
    parameter int unsigned MaxN      = 0,
    parameter int unsigned MaxK      = 0,
    parameter int unsigned PeLanes   = 4,  // K lanes per dot (power of two)
    // V2 column array: OutCols dot units share one A word and each reads its own
    // B row, so OutCols consecutive output columns complete per K step and the
    // MAC rate is OutCols x PeLanes. B is banked by column group (j % OutCols),
    // each group OperandWordsB/OutCols words, so the byte capacity is unchanged.
    // 1 is the single-dot engine (bit- and cycle-identical to the pre-V2 RTL).
    // Accumulate-mode jobs run one column at a time (their seed read owns the
    // single C read port); columns past n are masked.
    parameter int unsigned OutCols   = 1,
    parameter bit          DotPipeFloat = 1'b0, // 0: combinational g6lc_ai_pe_dot_float; 1: pipelined dot product with valid handshake
    // 0: combinational g6lc_ai_pe_dot (128 FO4 class); 1: g6lc_ai_pe_dot_pipe,
    // one tree level per stage on the SAME latency as the float pipe.
    parameter bit          DotPipeInt   = 1'b0,
    // r127: float accumulate through g6lc_ai_gemm_fp32_add_p3 (align_q +
    // candidate register = one extra pipeline flop vs p2). The fp32 result and
    // its metadata then land one cycle later, so a second capture stage (s2_*)
    // delays the whole s1 bundle by one edge and the commit/C-write moves one
    // cycle later. 0 = p2 + s1 (bit- and cycle-identical to the pre-change
    // RTL). Requires the same-set partial issue spacing to cover the extra
    // accumulate edge before enabling; qualification-gated.
    parameter bit          Fp32Pipe2    = 1'b0,
    parameter int unsigned MaxAROut  = 2,  // I3: multi-outstanding AR; live = 2
    // Shared DRAM stripe (g6lc_ai_island_cfg_pkg). N=1 leaves MaxBurstBeats
    // at 255 so the live 256³ fixture stays bit-identical. N>1 caps each
    // INCR at the 64 B stripe so GEMM and core L2 fills share one map.
    parameter int unsigned NrChannels = 1,
    parameter int unsigned ChanShift  = 6,
    parameter bit          ReuseBEn  = 1'b0,
    // Resident-B directory depth (VA-Turbo). With 2 slots the B bank is split in
    // halves and two panels that each fit a half stay resident together, so a
    // layer whose N spans two panels (the decode case that alternates them every
    // token) still hits. A panel that needs more than a half takes the whole bank
    // ("big") and evicts the other slot. 1 = the single resident key.
    parameter int unsigned ReuseBSlots = 2,
    parameter bit          ReuseAEn   = 1'b0,
    parameter int unsigned MaxElementBytes = 4,
    // Hyp timing seam: three elastic boundaries (AR, AW/W, R/B). Bypass is
    // available for ablation; job-visible completion still waits for B/R drain.
    parameter bit          AxiCuts = 1'b1,
    parameter type         axi_req_t  = logic,
    parameter type         axi_resp_t = logic
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        testmode_i,
    input  logic        start_i,
    input  logic [31:0] m_i,
    input  logic [31:0] n_i,
    input  logic [31:0] k_i,
    input  logic [15:0] lda_i,
    input  logic [15:0] ldb_i,
    // C row pitch in elements (0 = n, the single-engine contract). A cluster
    // dispatch hands each engine a column slice of one C panel, so the slice's
    // rows are `ldc` apart while its width is the slice's n.
    input  logic [15:0] ldc_i,
    input  logic [2:0]  numfmt_i,
    // flags.accmode == 01: seed every C[i][j] reduction from the word already in
    // memory (ST_LC loads the C tile first). The top grants/refuses; this only executes.
    input  logic        accumulate_i,
    input  logic [3:0]  ar_max_i,  // 0 = use parameter MaxAROut
    input  logic [AddrWidth-1:0] ptr_a_i,
    input  logic [AddrWidth-1:0] ptr_b_i,
    input  logic [AddrWidth-1:0] ptr_c_i,
    output logic        ready_o,
    output logic        done_o,
    output logic        err_o,
    // I3 PMU: sticky after last job (cleared on next start)
    output logic [31:0] pmu_r_beats_o,
    output logic [31:0] pmu_w_beats_o,
    output logic [31:0] pmu_cycles_o,
    // Stage-2 characterization: per-job cycles in each phase and stalled handshakes.
    // {STC, MAC, LB, LA} phase cycles; AR held without ready, R valid without ready
    // (MAC-side backpressure), W held without ready. Reset at job start like the others.
    output logic [3:0][31:0] pmu_phase_o,
    output logic [2:0][31:0] pmu_stall_o,
    input  logic        reuse_b_i,
    input  logic [31:0] reuse_b_epoch_i,
    input  logic        reuse_b_invalidate_i,
    output logic        pmu_reuse_b_hit_o,
    input  logic        reuse_a_i,
    input  logic [31:0] reuse_a_epoch_i,
    input  logic        reuse_a_invalidate_i,
    output logic        pmu_reuse_a_hit_o,
    output axi_req_t    axi_req_o,
    input  axi_resp_t   axi_resp_i
);

  // Bit-granular copies of the AXI aggregates. The master's ready signals may depend
  // on the slave's valids (legal), but on a whole-struct view that reads as a
  // request<->response loop; splitting keeps Verilator's cycle check exact.
  axi_req_t  axi_req_d /*verilator split_var*/;
  axi_resp_t axi_resp_s /*verilator split_var*/;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6870  makespan=14.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: ar_hold_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to ar_hold_q
// order expect: ar_hold_slot_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to ar_hold_slot_q
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node24100 c=3.50 slack=11.00 */
//     /* node24101 c=3.50 slack=11.00 */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     ar_hold_q <= …; // sv-timing: cycle 2/2 on clk_i
//     ar_hold_slot_q <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node24102 c=13.50 slack=1.00 */
//     /* node24103 c=13.50 slack=1.00 */
//     /* node24104 c=14.50 slack=0.00 */
//     /* node24105 c=14.50 slack=0.00 */
//     /* node24106 c=14.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6883  makespan=5.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: dot_cv_pipe  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to dot_cv_pipe
// order expect: dot_first_pipe  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to dot_first_pipe
// order expect: dot_i_pipe  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to dot_i_pipe
// order expect: dot_j_pipe  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to dot_j_pipe
// order expect: dot_last_pipe  ready_cycle=1  ready_fo4=5.500  OpenSTA: report_timing -from clk_i -to dot_last_pipe
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     dot_cv_pipe <= …; // sv-timing: cycle 1/1 on clk_i
//     dot_first_pipe <= …; // sv-timing: cycle 1/1 on clk_i
//     dot_i_pipe <= …; // sv-timing: cycle 1/1 on clk_i
//     dot_j_pipe <= …; // sv-timing: cycle 1/1 on clk_i
//     dot_last_pipe <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node24134 c=3.50 slack=2.00 */
//     /* node24135 c=3.50 slack=2.00 */
//     /* node24136 c=3.50 slack=2.00 */
//     /* node24137 c=3.50 slack=2.00 */
//     /* node24138 c=3.50 slack=2.00 */
//     /* node24139 c=5.50 slack=0.00 */
//     /* node24140 c=5.50 slack=0.00 */
//     /* node24141 c=5.50 slack=0.00 */
//     /* node24142 c=5.50 slack=0.00 */
//     /* node24143 c=5.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6916  makespan=65.500 FO4  cycle_count=9  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: b_base_q  ready_cycle=9  ready_fo4=65.500  OpenSTA: report_timing -from clk_i -to b_base_q
// order expect: big_q  ready_cycle=2  ready_fo4=15.500  OpenSTA: report_timing -from clk_i -to big_q
// order expect: cacheable_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to cacheable_q
// order expect: cur_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to cur_q
// order expect: epoch_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to epoch_q
// order expect: fmt_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to fmt_q
// order expect: invalidated_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to invalidated_q
// order expect: job_epoch_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to job_epoch_q
// order expect: k_saved_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to k_saved_q
// order expect: ldb_saved_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to ldb_saved_q
// order expect: n_saved_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to n_saved_q
// order expect: pmu_reuse_b_hit_o  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to pmu_reuse_b_hit_o
// order expect: ptr_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to ptr_q
// order expect: reuse_b_skip_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to reuse_b_skip_q
// order expect: valid_q  ready_cycle=2  ready_fo4=15.500  OpenSTA: report_timing -from clk_i -to valid_q
// order expect: victim_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to victim_q
// --- factor stage 1/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node24180 c=3.50 slack=62.00 */
//     /* node24181 c=3.50 slack=62.00 */
//     /* node24182 c=3.50 slack=62.00 */
//     /* node24183 c=3.50 slack=62.00 */
//     /* node24184 c=3.50 slack=62.00 */
//     /* node24185 c=3.50 slack=62.00 */
//     /* node24186 c=3.50 slack=62.00 */
//     /* node24187 c=3.50 slack=62.00 */
//     /* node24188 c=3.50 slack=62.00 */
//     /* node24189 c=3.50 slack=62.00 */
//     /* node24190 c=3.50 slack=62.00 */
//     /* node24191 c=3.50 slack=62.00 */
//     /* node24192 c=3.50 slack=62.00 */
//     /* node24193 c=3.50 slack=62.00 */
//     /* node24194 c=3.50 slack=62.00 */
//     /* node24195 c=3.50 slack=62.00 */
//     /* node24219 c=4.50 slack=61.00 */
//     /* node24220 c=4.50 slack=61.00 */
//     /* node24221 c=4.50 slack=61.00 */
//   end
// end
// --- factor stage 2/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     big_q <= …; // sv-timing: cycle 2/9 on clk_i
//     cacheable_q <= …; // sv-timing: cycle 2/9 on clk_i
//     cur_q <= …; // sv-timing: cycle 2/9 on clk_i
//     epoch_q <= …; // sv-timing: cycle 2/9 on clk_i
//     fmt_q <= …; // sv-timing: cycle 2/9 on clk_i
//     invalidated_q <= …; // sv-timing: cycle 2/9 on clk_i
//     job_epoch_q <= …; // sv-timing: cycle 2/9 on clk_i
//     k_saved_q <= …; // sv-timing: cycle 2/9 on clk_i
//     ldb_saved_q <= …; // sv-timing: cycle 2/9 on clk_i
//     n_saved_q <= …; // sv-timing: cycle 2/9 on clk_i
//     pmu_reuse_b_hit_o <= …; // sv-timing: cycle 2/9 on clk_i
//     ptr_q <= …; // sv-timing: cycle 2/9 on clk_i
//     reuse_b_skip_q <= …; // sv-timing: cycle 2/9 on clk_i
//     valid_q <= …; // sv-timing: cycle 2/9 on clk_i
//     victim_q <= …; // sv-timing: cycle 2/9 on clk_i
//     /* node24196 c=13.50 slack=52.00 */
//     /* node24197 c=13.50 slack=52.00 */
//     /* node24198 c=13.50 slack=52.00 */
//     /* node24199 c=13.50 slack=52.00 */
//     /* node24200 c=13.50 slack=52.00 */
//     /* node24201 c=13.50 slack=52.00 */
//     /* node24202 c=13.50 slack=52.00 */
//     /* node24203 c=14.50 slack=51.00 */
//     /* node24205 c=15.50 slack=50.00 */
//     /* node24206 c=15.50 slack=50.00 */
//     /* node24207 c=15.50 slack=50.00 */
//     /* node24208 c=15.50 slack=50.00 */
//     /* node24209 c=15.50 slack=50.00 */
//     /* node24210 c=9.50 slack=56.00 */
//     /* node24211 c=12.50 slack=53.00 */
//     /* node24212 c=12.50 slack=53.00 */
//     /* node24213 c=12.50 slack=53.00 */
//     /* node24214 c=12.50 slack=53.00 */
//     /* node24215 c=12.50 slack=53.00 */
//     /* node24216 c=12.50 slack=53.00 */
//     /* node24217 c=12.50 slack=53.00 */
//     /* node24218 c=11.50 slack=54.00 */
//   end
// end
// --- factor stage 3/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 3: no capture on this edge (slack) */
//   end
// end
// --- factor stage 4/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 4: no capture on this edge (slack) */
//   end
// end
// --- factor stage 5/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 5: no capture on this edge (slack) */
//   end
// end
// --- factor stage 6/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 6: no capture on this edge (slack) */
//   end
// end
// --- factor stage 7/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 7: no capture on this edge (slack) */
//   end
// end
// --- factor stage 8/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 8: no capture on this edge (slack) */
//   end
// end
// --- factor stage 9/9  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     b_base_q <= …; // sv-timing: cycle 9/9 on clk_i
//     /* node24204 c=65.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6929  makespan=18.300 FO4  cycle_count=3  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: cacheable_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to cacheable_q
// order expect: epoch_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to epoch_q
// order expect: fmt_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to fmt_q
// order expect: invalidated_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to invalidated_q
// order expect: job_epoch_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to job_epoch_q
// order expect: k_saved_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to k_saved_q
// order expect: lda_saved_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to lda_saved_q
// order expect: m_saved_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to m_saved_q
// order expect: pmu_reuse_a_hit_o  ready_cycle=2  ready_fo4=15.500  OpenSTA: report_timing -from clk_i -to pmu_reuse_a_hit_o
// order expect: ptr_q  ready_cycle=2  ready_fo4=11.500  OpenSTA: report_timing -from clk_i -to ptr_q
// order expect: reuse_a_skip_q  ready_cycle=3  ready_fo4=18.300  OpenSTA: report_timing -from clk_i -to reuse_a_skip_q
// order expect: valid_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to valid_q
// --- factor stage 1/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node24234 c=3.50 slack=14.80 */
//     /* node24235 c=3.50 slack=14.80 */
//     /* node24236 c=3.50 slack=14.80 */
//     /* node24237 c=3.50 slack=14.80 */
//     /* node24238 c=3.50 slack=14.80 */
//     /* node24239 c=3.50 slack=14.80 */
//     /* node24240 c=3.50 slack=14.80 */
//     /* node24241 c=3.50 slack=14.80 */
//     /* node24242 c=3.50 slack=14.80 */
//     /* node24243 c=3.50 slack=14.80 */
//     /* node24244 c=3.50 slack=14.80 */
//     /* node24245 c=3.50 slack=14.80 */
//     /* node24261 c=4.85 slack=13.45 */
//     /* node24262 c=4.85 slack=13.45 */
//     /* node24263 c=4.85 slack=13.45 */
//     /* node24264 c=4.85 slack=13.45 */
//   end
// end
// --- factor stage 2/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     cacheable_q <= …; // sv-timing: cycle 2/3 on clk_i
//     epoch_q <= …; // sv-timing: cycle 2/3 on clk_i
//     fmt_q <= …; // sv-timing: cycle 2/3 on clk_i
//     invalidated_q <= …; // sv-timing: cycle 2/3 on clk_i
//     job_epoch_q <= …; // sv-timing: cycle 2/3 on clk_i
//     k_saved_q <= …; // sv-timing: cycle 2/3 on clk_i
//     lda_saved_q <= …; // sv-timing: cycle 2/3 on clk_i
//     m_saved_q <= …; // sv-timing: cycle 2/3 on clk_i
//     pmu_reuse_a_hit_o <= …; // sv-timing: cycle 2/3 on clk_i
//     ptr_q <= …; // sv-timing: cycle 2/3 on clk_i
//     valid_q <= …; // sv-timing: cycle 2/3 on clk_i
//     /* node24246 c=13.50 slack=4.80 */
//     /* node24248 c=13.50 slack=4.80 */
//     /* node24249 c=13.50 slack=4.80 */
//     /* node24250 c=13.50 slack=4.80 */
//     /* node24251 c=13.50 slack=4.80 */
//     /* node24252 c=14.50 slack=3.80 */
//     /* node24253 c=15.50 slack=2.80 */
//     /* node24254 c=11.50 slack=6.80 */
//     /* node24255 c=11.50 slack=6.80 */
//     /* node24256 c=11.50 slack=6.80 */
//     /* node24257 c=11.50 slack=6.80 */
//     /* node24258 c=11.50 slack=6.80 */
//     /* node24259 c=11.50 slack=6.80 */
//     /* node24260 c=11.50 slack=6.80 */
//   end
// end
// --- factor stage 3/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     reuse_a_skip_q <= …; // sv-timing: cycle 3/3 on clk_i
//     /* node24247 c=18.30 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6941  makespan=19.300 FO4  cycle_count=3  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: pmu_phase_q  ready_cycle=3  ready_fo4=19.300  OpenSTA: report_timing -from clk_i -to pmu_phase_q
// order expect: pmu_stall_q  ready_cycle=3  ready_fo4=19.300  OpenSTA: report_timing -from clk_i -to pmu_stall_q
// --- factor stage 1/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node24276 c=3.50 slack=15.80 */
//     /* node24277 c=3.50 slack=15.80 */
//   end
// end
// --- factor stage 2/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 2: no capture on this edge (slack) */
//     /* node24278 c=13.50 slack=5.80 */
//     /* node24279 c=13.50 slack=5.80 */
//   end
// end
// --- factor stage 3/3  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     pmu_phase_q <= …; // sv-timing: cycle 3/3 on clk_i
//     pmu_stall_q <= …; // sv-timing: cycle 3/3 on clk_i
//     /* node24280 c=19.30 slack=0.00 */
//     /* node24281 c=19.30 slack=0.00 */
//     /* node24282 c=19.30 slack=0.00 */
//     /* node24283 c=19.30 slack=0.00 */
//     /* node24284 c=19.30 slack=0.00 */
//     /* node24285 c=19.30 slack=0.00 */
//     /* node24286 c=19.30 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6953  makespan=40.000 FO4  cycle_count=5  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: acc_mode_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to acc_mode_q
// order expect: acc_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to acc_q
// order expect: ar_i_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ar_i_q
// order expect: ar_inflight_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ar_inflight_q
// order expect: ar_j_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ar_j_q
// order expect: ar_lane_mem_q  ready_cycle=2  ready_fo4=9.350  OpenSTA: report_timing -from clk_i -to ar_lane_mem_q
// order expect: ar_slot_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ar_slot_q
// order expect: ar_t_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ar_t_q
// order expect: aw_sent_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to aw_sent_q
// order expect: burst_first_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to burst_first_q
// order expect: c_cols_done_q  ready_cycle=5  ready_fo4=40.000  OpenSTA: report_timing -from clk_i -to c_cols_done_q
// order expect: c_cols_row_q  ready_cycle=3  ready_fo4=19.700  OpenSTA: report_timing -from clk_i -to c_cols_row_q
// order expect: c_lo_q  ready_cycle=1  ready_fo4=4.500  OpenSTA: report_timing -from clk_i -to c_lo_q
// order expect: c_pair_hold_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to c_pair_hold_q
// order expect: c_rows_done_q  ready_cycle=3  ready_fo4=18.500  OpenSTA: report_timing -from clk_i -to c_rows_done_q
// order expect: done_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to done_q
// order expect: dot_pending_q  ready_cycle=3  ready_fo4=17.665  OpenSTA: report_timing -from clk_i -to dot_pending_q
// order expect: err_q  ready_cycle=2  ready_fo4=10.500  OpenSTA: report_timing -from clk_i -to err_q
// order expect: i_q  ready_cycle=3  ready_fo4=22.500  OpenSTA: report_timing -from clk_i -to i_q
// order expect: j_q  ready_cycle=3  ready_fo4=22.500  OpenSTA: report_timing -from clk_i -to j_q
// order expect: k_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to k_q
// order expect: lda_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to lda_q
// order expect: ldb_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ldb_q
// order expect: ldc_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to ldc_q
// order expect: m_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to m_q
// order expect: n_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to n_q
// order expect: numfmt_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to numfmt_q
// order expect: pa_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to pa_q
// order expect: pb_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to pb_q
// order expect: pc_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to pc_q
// order expect: pitch_sh_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to pitch_sh_q
// order expect: pmu_cy_q  ready_cycle=3  ready_fo4=18.300  OpenSTA: report_timing -from clk_i -to pmu_cy_q
// order expect: pmu_r_q  ready_cycle=3  ready_fo4=20.300  OpenSTA: report_timing -from clk_i -to pmu_r_q
// order expect: pmu_w_q  ready_cycle=3  ready_fo4=20.300  OpenSTA: report_timing -from clk_i -to pmu_w_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: stc_elem_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to stc_elem_q
// order expect: stc_i_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to stc_i_q
// order expect: stc_j_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to stc_j_q
// order expect: stc_w_left_q  ready_cycle=2  ready_fo4=13.500  OpenSTA: report_timing -from clk_i -to stc_w_left_q
// order expect: sum_cv_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_cv_q
// order expect: sum_first_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_first_q
// order expect: sum_i_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_i_q
// order expect: sum_j_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_j_q
// order expect: sum_last_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_last_q
// order expect: sum_q  ready_cycle=2  ready_fo4=9.000  OpenSTA: report_timing -from clk_i -to sum_q
// order expect: sum_v_q  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from clk_i -to sum_v_q
// order expect: t_q  ready_cycle=3  ready_fo4=22.500  OpenSTA: report_timing -from clk_i -to t_q
// order expect: w_sent_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to w_sent_q
// order expect: wide_c_q  ready_cycle=2  ready_fo4=14.500  OpenSTA: report_timing -from clk_i -to wide_c_q
// order expect: wsh_q  ready_cycle=3  ready_fo4=17.000  OpenSTA: report_timing -from clk_i -to wsh_q
// --- factor stage 1/5  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     acc_q <= …; // sv-timing: cycle 1/5 on clk_i
//     aw_sent_q <= …; // sv-timing: cycle 1/5 on clk_i
//     c_lo_q <= …; // sv-timing: cycle 1/5 on clk_i
//     done_q <= …; // sv-timing: cycle 1/5 on clk_i
//     state_q <= …; // sv-timing: cycle 1/5 on clk_i
//     w_sent_q <= …; // sv-timing: cycle 1/5 on clk_i
//     /* node24807 c=3.50 slack=36.50 */
//     /* node24808 c=3.50 slack=36.50 */
//     /* node24809 c=3.50 slack=36.50 */
//     /* node24810 c=3.50 slack=36.50 */
//     /* node24811 c=3.50 slack=36.50 */
//     /* node24812 c=3.50 slack=36.50 */
//     /* node24813 c=3.50 slack=36.50 */
//     /* node24814 c=3.50 slack=36.50 */
//     /* node24815 c=3.50 slack=36.50 */
//     /* node24816 c=3.50 slack=36.50 */
//     /* node24817 c=3.50 slack=36.50 */
//     /* node24818 c=3.50 slack=36.50 */
//     /* node24819 c=3.50 slack=36.50 */
//     /* node24820 c=3.50 slack=36.50 */
//     /* node24821 c=3.50 slack=36.50 */
//     /* node24822 c=3.50 slack=36.50 */
//     /* node24823 c=3.50 slack=36.50 */
//     /* node24824 c=3.50 slack=36.50 */
//     /* node24825 c=3.50 slack=36.50 */
//     /* node24826 c=3.50 slack=36.50 */
//     /* node24827 c=3.50 slack=36.50 */
//     /* node24828 c=3.50 slack=36.50 */
//     /* node24829 c=3.50 slack=36.50 */
//     /* node24830 c=3.50 slack=36.50 */
//     /* node24831 c=3.50 slack=36.50 */
//     /* node24832 c=3.50 slack=36.50 */
//     /* node24833 c=3.50 slack=36.50 */
//     /* node24834 c=3.50 slack=36.50 */
//     /* node24835 c=3.50 slack=36.50 */
//     /* node24836 c=3.50 slack=36.50 */
//     /* node24837 c=3.50 slack=36.50 */
//     /* node24838 c=3.50 slack=36.50 */
//     /* node24839 c=3.50 slack=36.50 */
//     /* node24840 c=3.50 slack=36.50 */
//     /* node24841 c=3.50 slack=36.50 */
//     /* node24842 c=3.50 slack=36.50 */
//     /* node24843 c=3.50 slack=36.50 */
//     /* node24844 c=3.50 slack=36.50 */
//     /* node24845 c=3.50 slack=36.50 */
//     /* node24846 c=3.50 slack=36.50 */
//     /* node24847 c=3.50 slack=36.50 */
//     /* node24848 c=3.50 slack=36.50 */
//     /* node24849 c=3.50 slack=36.50 */
//     /* node24850 c=3.50 slack=36.50 */
//     /* node24851 c=3.50 slack=36.50 */
//     /* node24852 c=3.50 slack=36.50 */
//     /* node24853 c=3.50 slack=36.50 */
//     /* node24854 c=3.50 slack=36.50 */
//     /* node24855 c=3.50 slack=36.50 */
//     /* node24856 c=3.50 slack=36.50 */
//     /* node24857 c=3.50 slack=36.50 */
//     /* node24858 c=3.50 slack=36.50 */
//     /* node24873 c=3.50 slack=36.50 */
//     /* node24877 c=3.50 slack=36.50 */
//     /* node24878 c=3.50 slack=36.50 */
//     /* node24879 c=3.50 slack=36.50 */
//     /* node24880 c=3.50 slack=36.50 */
//     /* node24881 c=4.50 slack=35.50 */
//     /* node24882 c=4.50 slack=35.50 */
//     /* node24883 c=4.50 slack=35.50 */
//     /* node24889 c=0.00 slack=40.00 */
//     /* node24890 c=0.00 slack=40.00 */
//     /* node24891 c=0.00 slack=40.00 */
//     /* node24892 c=0.00 slack=40.00 */
//     /* node24893 c=0.00 slack=40.00 */
//     /* node24894 c=0.00 slack=40.00 */
//     /* node24895 c=0.00 slack=40.00 */
//     /* node24896 c=0.00 slack=40.00 */
//     /* node24897 c=0.00 slack=40.00 */
//     /* node24898 c=0.00 slack=40.00 */
//     /* node24899 c=3.50 slack=36.50 */
//     /* node24900 c=3.50 slack=36.50 */
//     /* node24901 c=3.50 slack=36.50 */
//     /* node24903 c=4.50 slack=35.50 */
//     /* node24907 c=3.50 slack=36.50 */
//     /* node24970 c=4.50 slack=35.50 */
//     /* node24971 c=4.50 slack=35.50 */
//     /* node24972 c=6.50 slack=33.50 */
//   end
// end
// --- factor stage 2/5  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     acc_mode_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_i_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_inflight_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_j_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_lane_mem_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_slot_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ar_t_q <= …; // sv-timing: cycle 2/5 on clk_i
//     burst_first_q <= …; // sv-timing: cycle 2/5 on clk_i
//     c_pair_hold_q <= …; // sv-timing: cycle 2/5 on clk_i
//     err_q <= …; // sv-timing: cycle 2/5 on clk_i
//     k_q <= …; // sv-timing: cycle 2/5 on clk_i
//     lda_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ldb_q <= …; // sv-timing: cycle 2/5 on clk_i
//     ldc_q <= …; // sv-timing: cycle 2/5 on clk_i
//     m_q <= …; // sv-timing: cycle 2/5 on clk_i
//     n_q <= …; // sv-timing: cycle 2/5 on clk_i
//     numfmt_q <= …; // sv-timing: cycle 2/5 on clk_i
//     pa_q <= …; // sv-timing: cycle 2/5 on clk_i
//     pb_q <= …; // sv-timing: cycle 2/5 on clk_i
//     pc_q <= …; // sv-timing: cycle 2/5 on clk_i
//     pitch_sh_q <= …; // sv-timing: cycle 2/5 on clk_i
//     stc_elem_q <= …; // sv-timing: cycle 2/5 on clk_i
//     stc_i_q <= …; // sv-timing: cycle 2/5 on clk_i
//     stc_j_q <= …; // sv-timing: cycle 2/5 on clk_i
//     stc_w_left_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_cv_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_first_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_i_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_j_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_last_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_q <= …; // sv-timing: cycle 2/5 on clk_i
//     sum_v_q <= …; // sv-timing: cycle 2/5 on clk_i
//     wide_c_q <= …; // sv-timing: cycle 2/5 on clk_i
//     /* node24859 c=9.00 slack=31.00 */
//     /* node24860 c=9.00 slack=31.00 */
//     /* node24861 c=8.50 slack=31.50 */
//     /* node24862 c=9.00 slack=31.00 */
//     /* node24863 c=9.00 slack=31.00 */
//     /* node24864 c=9.00 slack=31.00 */
//     /* node24865 c=9.00 slack=31.00 */
//     /* node24866 c=8.50 slack=31.50 */
//     /* node24867 c=8.50 slack=31.50 */
//     /* node24868 c=8.50 slack=31.50 */
//     /* node24869 c=8.50 slack=31.50 */
//     /* node24870 c=8.50 slack=31.50 */
//     /* node24871 c=8.50 slack=31.50 */
//     /* node24872 c=8.50 slack=31.50 */
//     /* node24874 c=14.50 slack=25.50 */
//     /* node24875 c=14.50 slack=25.50 */
//     /* node24884 c=8.35 slack=31.65 */
//     /* node24885 c=9.35 slack=30.65 */
//     /* node24886 c=9.35 slack=30.65 */
//     /* node24887 c=9.35 slack=30.65 */
//     /* node24888 c=9.35 slack=30.65 */
//     /* node24911 c=13.50 slack=26.50 */
//     /* node24912 c=13.50 slack=26.50 */
//     /* node24913 c=13.50 slack=26.50 */
//     /* node24914 c=13.50 slack=26.50 */
//     /* node24915 c=13.50 slack=26.50 */
//     /* node24916 c=13.50 slack=26.50 */
//     /* node24917 c=13.50 slack=26.50 */
//     /* node24918 c=13.50 slack=26.50 */
//     /* node24919 c=13.50 slack=26.50 */
//     /* node24920 c=13.50 slack=26.50 */
//     /* node24921 c=13.50 slack=26.50 */
//     /* node24922 c=13.50 slack=26.50 */
//     /* node24923 c=13.50 slack=26.50 */
//     /* node24924 c=13.50 slack=26.50 */
//     /* node24925 c=13.50 slack=26.50 */
//     /* node24926 c=13.50 slack=26.50 */
//     /* node24927 c=13.50 slack=26.50 */
//     /* node24928 c=13.50 slack=26.50 */
//     /* node24929 c=13.50 slack=26.50 */
//     /* node24930 c=13.50 slack=26.50 */
//     /* node24931 c=13.50 slack=26.50 */
//     /* node24932 c=13.50 slack=26.50 */
//     /* node24933 c=13.50 slack=26.50 */
//     /* node24934 c=13.50 slack=26.50 */
//     /* node24935 c=13.50 slack=26.50 */
//     /* node24936 c=13.50 slack=26.50 */
//     /* node24937 c=13.50 slack=26.50 */
//     /* node24938 c=13.50 slack=26.50 */
//     /* node24939 c=13.50 slack=26.50 */
//     /* node24940 c=13.50 slack=26.50 */
//     /* node24941 c=13.50 slack=26.50 */
//     /* node24942 c=12.50 slack=27.50 */
//     /* node24943 c=12.50 slack=27.50 */
//     /* node24944 c=12.50 slack=27.50 */
//     /* node24945 c=12.50 slack=27.50 */
//     /* node24946 c=12.50 slack=27.50 */
//     /* node24947 c=12.50 slack=27.50 */
//     /* node24948 c=11.50 slack=28.50 */
//     /* node24949 c=11.50 slack=28.50 */
//     /* node24950 c=11.50 slack=28.50 */
//     /* node24951 c=10.50 slack=29.50 */
//     /* node24958 c=10.50 slack=29.50 */
//   end
// end
// --- factor stage 3/5  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     c_cols_row_q <= …; // sv-timing: cycle 3/5 on clk_i
//     c_rows_done_q <= …; // sv-timing: cycle 3/5 on clk_i
//     dot_pending_q <= …; // sv-timing: cycle 3/5 on clk_i
//     i_q <= …; // sv-timing: cycle 3/5 on clk_i
//     j_q <= …; // sv-timing: cycle 3/5 on clk_i
//     pmu_cy_q <= …; // sv-timing: cycle 3/5 on clk_i
//     pmu_r_q <= …; // sv-timing: cycle 3/5 on clk_i
//     pmu_w_q <= …; // sv-timing: cycle 3/5 on clk_i
//     t_q <= …; // sv-timing: cycle 3/5 on clk_i
//     wsh_q <= …; // sv-timing: cycle 3/5 on clk_i
//     /* node24876 c=17.00 slack=23.00 */
//     /* node24902 c=17.66 slack=22.34 */
//     /* node24904 c=18.50 slack=21.50 */
//     /* node24905 c=19.70 slack=20.30 */
//     /* node24908 c=18.30 slack=21.70 */
//     /* node24909 c=20.30 slack=19.70 */
//     /* node24910 c=20.30 slack=19.70 */
//     /* node24952 c=21.50 slack=18.50 */
//     /* node24953 c=21.50 slack=18.50 */
//     /* node24954 c=21.50 slack=18.50 */
//     /* node24955 c=21.50 slack=18.50 */
//     /* node24956 c=21.50 slack=18.50 */
//     /* node24957 c=21.50 slack=18.50 */
//     /* node24959 c=21.50 slack=18.50 */
//     /* node24960 c=21.50 slack=18.50 */
//     /* node24961 c=21.50 slack=18.50 */
//     /* node24962 c=21.50 slack=18.50 */
//     /* node24963 c=21.50 slack=18.50 */
//     /* node24964 c=21.50 slack=18.50 */
//     /* node24965 c=22.50 slack=17.50 */
//     /* node24966 c=22.50 slack=17.50 */
//     /* node24967 c=22.50 slack=17.50 */
//     /* node24968 c=22.50 slack=17.50 */
//     /* node24969 c=22.50 slack=17.50 */
//   end
// end
// --- factor stage 4/5  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 4: no capture on this edge (slack) */
//   end
// end
// --- factor stage 5/5  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     c_cols_done_q <= …; // sv-timing: cycle 5/5 on clk_i
//     /* node24906 c=40.00 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_gemm_seq  region=6954  makespan=89.200 FO4  cycle_count=12  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: lc_ar_busy_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to lc_ar_busy_q
// order expect: lc_beats_q  ready_cycle=12  ready_fo4=89.200  OpenSTA: report_timing -from clk_i -to lc_beats_q
// order expect: lc_buf_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to lc_buf_q
// order expect: lc_buf_v_q  ready_cycle=3  ready_fo4=17.500  OpenSTA: report_timing -from clk_i -to lc_buf_v_q
// order expect: lc_burst_left_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to lc_burst_left_q
// order expect: lc_e_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to lc_e_q
// order expect: lc_i_q  ready_cycle=3  ready_fo4=16.500  OpenSTA: report_timing -from clk_i -to lc_i_q
// order expect: lc_issued_q  ready_cycle=3  ready_fo4=16.500  OpenSTA: report_timing -from clk_i -to lc_issued_q
// order expect: lc_j_q  ready_cycle=3  ready_fo4=16.500  OpenSTA: report_timing -from clk_i -to lc_j_q
// order expect: lc_recv_q  ready_cycle=2  ready_fo4=12.500  OpenSTA: report_timing -from clk_i -to lc_recv_q
// order expect: lc_total_q  ready_cycle=8  ready_fo4=62.500  OpenSTA: report_timing -from clk_i -to lc_total_q
// order expect: lc_word_q  ready_cycle=3  ready_fo4=17.500  OpenSTA: report_timing -from clk_i -to lc_word_q
// --- factor stage 1/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node24973 c=3.50 slack=85.70 */
//     /* node24974 c=3.50 slack=85.70 */
//     /* node24975 c=3.50 slack=85.70 */
//     /* node24976 c=3.50 slack=85.70 */
//     /* node24977 c=3.50 slack=85.70 */
//     /* node24978 c=3.50 slack=85.70 */
//     /* node24979 c=3.50 slack=85.70 */
//     /* node24980 c=3.50 slack=85.70 */
//     /* node24981 c=3.50 slack=85.70 */
//     /* node24982 c=3.50 slack=85.70 */
//     /* node24983 c=3.50 slack=85.70 */
//     /* node24984 c=3.50 slack=85.70 */
//   end
// end
// --- factor stage 2/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     lc_ar_busy_q <= …; // sv-timing: cycle 2/12 on clk_i
//     lc_buf_q <= …; // sv-timing: cycle 2/12 on clk_i
//     lc_burst_left_q <= …; // sv-timing: cycle 2/12 on clk_i
//     lc_e_q <= …; // sv-timing: cycle 2/12 on clk_i
//     lc_recv_q <= …; // sv-timing: cycle 2/12 on clk_i
//     /* node24987 c=11.50 slack=77.70 */
//     /* node24988 c=11.50 slack=77.70 */
//     /* node24989 c=11.50 slack=77.70 */
//     /* node24990 c=11.50 slack=77.70 */
//     /* node24991 c=11.50 slack=77.70 */
//     /* node24992 c=11.50 slack=77.70 */
//     /* node24993 c=11.50 slack=77.70 */
//     /* node24994 c=11.50 slack=77.70 */
//     /* node24995 c=11.50 slack=77.70 */
//     /* node24996 c=11.50 slack=77.70 */
//     /* node24997 c=12.50 slack=76.70 */
//     /* node24998 c=12.50 slack=76.70 */
//     /* node25000 c=12.50 slack=76.70 */
//     /* node25001 c=12.50 slack=76.70 */
//     /* node25002 c=12.50 slack=76.70 */
//     /* node25003 c=12.50 slack=76.70 */
//     /* node25004 c=12.50 slack=76.70 */
//     /* node25005 c=12.50 slack=76.70 */
//     /* node25006 c=12.50 slack=76.70 */
//     /* node25012 c=13.50 slack=75.70 */
//   end
// end
// --- factor stage 3/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     lc_buf_v_q <= …; // sv-timing: cycle 3/12 on clk_i
//     lc_i_q <= …; // sv-timing: cycle 3/12 on clk_i
//     lc_issued_q <= …; // sv-timing: cycle 3/12 on clk_i
//     lc_j_q <= …; // sv-timing: cycle 3/12 on clk_i
//     lc_word_q <= …; // sv-timing: cycle 3/12 on clk_i
//     /* node24999 c=16.50 slack=72.70 */
//     /* node25007 c=16.50 slack=72.70 */
//     /* node25008 c=16.50 slack=72.70 */
//     /* node25009 c=16.50 slack=72.70 */
//     /* node25010 c=17.50 slack=71.70 */
//     /* node25011 c=17.50 slack=71.70 */
//   end
// end
// --- factor stage 4/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 4: no capture on this edge (slack) */
//   end
// end
// --- factor stage 5/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 5: no capture on this edge (slack) */
//   end
// end
// --- factor stage 6/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 6: no capture on this edge (slack) */
//   end
// end
// --- factor stage 7/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 7: no capture on this edge (slack) */
//   end
// end
// --- factor stage 8/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     lc_total_q <= …; // sv-timing: cycle 8/12 on clk_i
//     /* node24985 c=62.50 slack=26.70 */
//   end
// end
// --- factor stage 9/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 9: no capture on this edge (slack) */
//   end
// end
// --- factor stage 10/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 10: no capture on this edge (slack) */
//   end
// end
// --- factor stage 11/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 11: no capture on this edge (slack) */
//   end
// end
// --- factor stage 12/12  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     lc_beats_q <= …; // sv-timing: cycle 12/12 on clk_i
//     /* node24986 c=89.20 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // Local acceptance reserves metadata before a request crosses the cut.
  // The spill cells retain payload under stall and cut the reverse ready path;
  // simply delaying ready/valid would duplicate or lose AXI transactions.
  localparam int ArCutW = $bits(axi_req_d.ar);
  localparam int AwCutW = $bits(axi_req_d.aw);
  localparam int WCutW  = $bits(axi_req_d.w);
  localparam int RCutW  = $bits(axi_resp_i.r);
  localparam int BCutW  = $bits(axi_resp_i.b);
  logic [ArCutW-1:0] ar_cut_data;
  logic [AwCutW-1:0] aw_cut_data;
  logic [WCutW-1:0] w_cut_data;
  logic [RCutW-1:0] r_cut_data;
  logic [BCutW-1:0] b_cut_data;
  spill_register #(.T(logic [ArCutW-1:0]), .Bypass(!AxiCuts)) i_ar_cut (
    .clk_i, .rst_ni, .valid_i(axi_req_d.ar_valid), .ready_o(axi_resp_s.ar_ready),
    .data_i(axi_req_d.ar), .valid_o(axi_req_o.ar_valid),
    .ready_i(axi_resp_i.ar_ready), .data_o(ar_cut_data));
  spill_register #(.T(logic [AwCutW-1:0]), .Bypass(!AxiCuts)) i_aw_cut (
    .clk_i, .rst_ni, .valid_i(axi_req_d.aw_valid), .ready_o(axi_resp_s.aw_ready),
    .data_i(axi_req_d.aw), .valid_o(axi_req_o.aw_valid),
    .ready_i(axi_resp_i.aw_ready), .data_o(aw_cut_data));
  spill_register #(.T(logic [WCutW-1:0]), .Bypass(!AxiCuts)) i_w_cut (
    .clk_i, .rst_ni, .valid_i(axi_req_d.w_valid), .ready_o(axi_resp_s.w_ready),
    .data_i(axi_req_d.w), .valid_o(axi_req_o.w_valid),
    .ready_i(axi_resp_i.w_ready), .data_o(w_cut_data));
  spill_register #(.T(logic [RCutW-1:0]), .Bypass(!AxiCuts)) i_r_cut (
    .clk_i, .rst_ni, .valid_i(axi_resp_i.r_valid), .ready_o(axi_req_o.r_ready),
    .data_i(axi_resp_i.r), .valid_o(axi_resp_s.r_valid),
    .ready_i(axi_req_d.r_ready), .data_o(r_cut_data));
  spill_register #(.T(logic [BCutW-1:0]), .Bypass(!AxiCuts)) i_b_cut (
    .clk_i, .rst_ni, .valid_i(axi_resp_i.b_valid), .ready_o(axi_req_o.b_ready),
    .data_i(axi_resp_i.b), .valid_o(axi_resp_s.b_valid),
    .ready_i(axi_req_d.b_ready), .data_o(b_cut_data));
  assign axi_req_o.ar = ar_cut_data;
  assign axi_req_o.aw = aw_cut_data;
  assign axi_req_o.w = w_cut_data;
  assign axi_resp_s.r = r_cut_data;
  assign axi_resp_s.b = b_cut_data;

  localparam int unsigned LimM = (MaxM != 0) ? MaxM : MaxDim;
  localparam int unsigned LimN = (MaxN != 0) ? MaxN : MaxDim;
  localparam int unsigned LimK = (MaxK != 0) ? MaxK : MaxDim;
  localparam int unsigned LimHi = (LimM > LimN) ?
      ((LimM > LimK) ? LimM : LimK) : ((LimN > LimK) ? LimN : LimK);
  // C: j runs to LimN. A rows are LimM, B rows are LimN, K is LimK.
  localparam int unsigned KPerBank     = (LimN + PeLanes - 1) / PeLanes;
  localparam int unsigned BankWords    = LimM * KPerBank;
  localparam int unsigned BankAddrW    = (BankWords > 1) ? $clog2(BankWords) : 1;
  localparam int unsigned OperandKPerBank = (MaxElementBytes * LimK + PeLanes - 1) / PeLanes;
  localparam int unsigned OperandWordsA = LimM * OperandKPerBank;
  localparam int unsigned OperandWordsB = LimN * OperandKPerBank;
  localparam int unsigned OperandBankWords = (OperandWordsA > OperandWordsB) ?
      OperandWordsA : OperandWordsB;
  localparam int unsigned OperandBankAddrW = (OperandBankWords > 1) ? $clog2(OperandBankWords) : 1;
  localparam int unsigned LaneW        = (PeLanes > 1) ? $clog2(PeLanes) : 1;
  localparam int unsigned ColShift     = (OutCols > 1) ? $clog2(OutCols) : 0;
  localparam int unsigned ColW         = (OutCols > 1) ? $clog2(OutCols) : 1;
  // B bank words per column group (the flat pitch applies per group).
  localparam int unsigned OperandWordsBGrp = OperandWordsB >> ColShift;
  // Flat panel mapping (K-split-to-residency): operand rows are stored at a
  // per-job pitch of 2^pitch_sh_q bank words (pitch = next power of two of
  // ceil(k_bytes / PeLanes)), not at the fixed LimK pitch. The K box therefore
  // becomes a BYTE capacity -- n * pitch <= OperandWordsB and m * pitch <=
  // OperandWordsA -- so a 256 x 1024 INT8 panel occupies the same bank as a
  // 512 x 512 one and is one job (one resident key) instead of two chained K
  // blocks. The power-of-two pitch keeps the row address a shift (no runtime
  // multiplier); its cost is up to 2x row slack for k_bytes that are not a
  // power-of-two multiple of PeLanes. PeLanes must be a power of two.
  localparam int unsigned LaneShift    = (PeLanes > 1) ? $clog2(PeLanes) : 0;
  localparam int unsigned PitchShW     = $clog2(OperandBankAddrW + 1);
  // VA-turbo reuse keys must hold every accepted m and n; k is 16 bits (lda/ldb width).
  localparam int unsigned DimW = $clog2(LimHi + 1);
  // AXI beat geometry (I3: wider DataWidth raises BytesPerBeat without RTL rewrite)
  localparam int unsigned BytesPerBeat  = DataWidth / 8;
  localparam int unsigned ElemsPerBeat  = (BytesPerBeat > PeLanes) ? PeLanes : BytesPerBeat;
  localparam int unsigned ElemsPerBeatShift = (ElemsPerBeat > 1) ? $clog2(ElemsPerBeat) : 0;
  localparam int unsigned BeatAlignW    = (BytesPerBeat > 1) ? $clog2(BytesPerBeat) : 1;
  localparam int unsigned BeatLaneW     = (BytesPerBeat > 1) ? $clog2(BytesPerBeat) : 1;
  // Max beats per AR/AW (AXI4 max 256 → len=255; keep ≤255 for 8-bit counters)
  localparam int unsigned MaxBurstBeats = 255;
  // Inflight counter width; live MaxAROut=2 → AROutW=2 (bit-identical).
  localparam int unsigned AROutW = (MaxAROut <= 1) ? 1 : $clog2(MaxAROut + 1);
  // Dynamic AR cap from policy prefetch_depth (0 = fall back to MaxAROut)
  logic [AROutW-1:0] ar_max_eff, ar_max_eff_in;
  assign ar_max_eff_in = (ar_max_i != '0 && ar_max_i <= AROutW'(MaxAROut))
                         ? AROutW'(ar_max_i)
                         : AROutW'(MaxAROut);
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_max_eff_q
    if (!rst_ni)                         ar_max_eff <= AROutW'(MaxAROut);
    else if (state_q == ST_IDLE && start_i) ar_max_eff <= ar_max_eff_in;
  end
  // N=1 keeps a single AXI ID (cookie / HARD identity). N>1 with a full-beat
  // drain uses one ID per outstanding AR so UNIQUE_IDS=1 can issue into two
  // channels at once. PeLanes < BytesPerBeat keeps the leftover-beat path
  // and therefore the in-order single-ID sequence.
  localparam bit          SplitArId = (NrChannels > 1) && (PeLanes >= BytesPerBeat);
  localparam int unsigned ARSlotW   = (MaxAROut <= 1) ? 1 : $clog2(MaxAROut);
  localparam logic [IdWidth-1:0] ArIdBase = IdWidth'(2);
  // pragma translate_off
  initial begin
    assert (MaxElementBytes inside {1, 2, 4})
      else $error("g6lc_ai_gemm_seq: MaxElementBytes must be 1, 2 or 4");
    assert (MaxAROut >= 1 && MaxAROut <= 8)
      else $error("g6lc_ai_gemm_seq: MaxAROut=%0d not in [1,8] (I3)", MaxAROut);
    assert (g6lc_ai_island_cfg_pkg::dram_channels_ok(NrChannels))
      else $error("g6lc_ai_gemm_seq: NrChannels=%0d not in {1,2,4,8}", NrChannels);
    assert (ChanShift >= 3 && ChanShift <= 16)
      else $error("g6lc_ai_gemm_seq: ChanShift=%0d out of range", ChanShift);
    // The held-beat absorber was removed with the B oct-drain. A beat wider
    // than PeLanes would drop the bytes this cycle does not take.
    assert (PeLanes >= (DataWidth / 8))
      else $error("g6lc_ai_gemm_seq: PeLanes=%0d < %0d bytes/beat",
                  PeLanes, DataWidth / 8);
    assert ((PeLanes & (PeLanes - 1)) == 0)
      else $error("g6lc_ai_gemm_seq: PeLanes=%0d must be a power of two (flat panel pitch is a shift)", PeLanes);
    assert (OutCols >= 1 && (OutCols & (OutCols - 1)) == 0 && OutCols <= PeLanes && OutCols <= LimN)
      else $error("g6lc_ai_gemm_seq: OutCols=%0d must be a power of two, <= PeLanes and <= LimN", OutCols);
  end
  // pragma translate_on

  typedef enum logic [3:0] {
    ST_IDLE  = 4'd0,
    ST_CHK   = 4'd1,
    ST_LA    = 4'd2,
    ST_LB    = 4'd3,
    ST_MAC   = 4'd4,
    ST_STC   = 4'd5,
    ST_DONE  = 4'd6,
    ST_LC    = 4'd7,  // accumulate: load the existing C tile before the MAC
    ST_PREP  = 4'd8   // residency facts, parallel with descriptor capture
  } state_e;

  state_e state_q, state_d;
  logic [31:0] m_q, n_q, k_q;
  logic [15:0] lda_q, ldb_q;
  logic [2:0]  numfmt_q;
  logic [31:0] mac_step;
  logic [31:0] k_bytes;
  logic [AddrWidth-1:0] pa_q, pb_q, pc_q;

  // i,j element indices; t is reduction base (multiple of PeLanes during MAC
  // for INT8, multiple of 2*PeLanes for INT4)
  logic [31:0] i_q, j_q, t_q;
  logic [15:0] ldc_q;
  logic [31:0] ldc_eff;
  assign ldc_eff = (ldc_q == 16'd0) ? n_q : 32'(ldc_q);
  // r22: two accumulator sets. Consecutive issue slots alternate between the
  // column group at j_q (set 0) and the one at j_q + cols_eff (set 1), so a
  // dependent addition on one set is two cycles apart and the FP adder holds
  // one register between alignment and normalization.
  logic [31:0] acc_q [2][OutCols];
  logic [31:0] acc_d [2][OutCols];
  logic        ph_q;              // issue slot within the pair
  logic [31:0] j_pair_q;          // j_q + cols_eff, refreshed every cycle
  logic [31:0] j_issue;
  logic        pair_present;
  logic        sum_ph_q, sum_ph_d;
  // F0b-2: one-cycle pipeline between the PE's pure reduction and the
  // accumulator. The pipeline carries not just the sum, but the i/j address
  // and first/last flags, because the C write and accumulator reset now happen
  // one cycle after the operands were issued.
  logic [31:0] sum_q [OutCols];
  logic [31:0] sum_d [OutCols];
  logic        sum_cv_q [OutCols];  // column g of the drained group is a real column
  logic        sum_cv_d [OutCols];
  logic        sum_v_q, sum_v_d;
  logic        sum_first_q, sum_first_d;
  logic        sum_last_q, sum_last_d;
  // r21 commit token (completed element written from acc_q one edge later)
  logic commit_v_q, commit_ph_q;
  logic [31:0] commit_i_q, commit_j_q;
  logic [OutCols-1:0] commit_cv_q;
  // r22 accumulate stage 1 (aligned operands registered inside the adders)
  logic s1_v_q, s1_ph_q, s1_last_q;
  logic [31:0] s1_i_q, s1_j_q;
  logic [OutCols-1:0] s1_cv_q, s1_bypass_q;
  logic [31:0] s1_int_q [OutCols];
  logic [31:0] s1_raw_q [OutCols];
  // r127 Fp32Pipe2: stage-2 capture = the whole s1 result bundle delayed one
  // more edge, so the fp32_add_p3 result (one flop deeper than p2) lands on a
  // valid strobe. Only consumed when Fp32Pipe2 && pe_float_en (use_s2); int
  // jobs and the default build keep the s1 timing.
  logic        s2_v_q, s2_ph_q, s2_last_q;
  logic [31:0] s2_i_q, s2_j_q;
  logic [OutCols-1:0] s2_cv_q, s2_bypass_q;
  logic [31:0] s2_raw_q [OutCols];
  logic        use_s2;
  logic [31:0] sum_i_q, sum_i_d;
  logic [31:0] sum_j_q, sum_j_d;
  logic        err_q, err_d;
  logic        done_q;
  // Accumulate mode (latched from accumulate_i at start).
  logic        acc_mode_q;
  // ST_LC loader: one outstanding burst, one 32-bit C word written per cycle.
  localparam int unsigned WordsPerBeat = (DataWidth >= 32) ? DataWidth / 32 : 1;
  localparam int unsigned LcWordW      = (WordsPerBeat > 1) ? $clog2(WordsPerBeat) : 1;
  logic [31:0]            lc_total_q, lc_beats_q;   // words, beats
  logic [31:0]            lc_issued_q, lc_recv_q;   // beats issued / received
  logic [7:0]             lc_burst_left_q;
  logic                   lc_ar_busy_q;
  logic [DataWidth-1:0]   lc_buf_q;
  logic                   lc_buf_v_q;
  logic [LcWordW-1:0]     lc_word_q;
  logic [31:0]            lc_e_q, lc_i_q, lc_j_q;
  // next-state (driven in the main process)
  logic                   lc_ar_fire, lc_r_fire, lc_w_fire;
  logic [7:0]             lc_ar_beats;
  // Multi-outstanding AR count (0..MaxAROut); AW still single-outstanding
  logic [AROutW-1:0] ar_inflight_q, ar_inflight_d;
  logic        aw_sent_q, aw_sent_d;
  logic        w_sent_q, w_sent_d;
  // First R of head outstanding AR uses stored lane0; later Rs beat-aligned
  logic        burst_first_q, burst_first_d;
  // Issue cursor (AR address) vs receive cursor (i_q/j_q/t_q write position)
  logic [31:0] ar_i_q, ar_t_q, ar_j_q;  // A: (ar_i,ar_t); B: (ar_t,ar_j)
  logic        ar_i_en, ar_t_en, ar_j_en;
  logic [31:0] ar_i_d, ar_t_d, ar_j_d;
  // Per-outstanding first-byte lane (in-order R, same AR id)
  logic [BeatLaneW-1:0] ar_lane_mem_q [MaxAROut];
  logic [BeatLaneW-1:0] ar_lane_push;
  logic                 ar_lane_push_en;
  logic                 ar_lane_pop_en;
  logic [BeatLaneW-1:0] ar_head_lane;
  // N>1: per-outstanding write cursor so R may complete out of order.
  typedef struct packed {
    logic                 valid;
    logic                 first;
    logic [BeatLaneW-1:0] lane0;
    logic [31:0]          row;
    logic [31:0]          col;
    logic [31:0]          rem;   // k_bytes - col
  } ar_slot_t;
  ar_slot_t             ar_slot_q [MaxAROut];
  logic                 ar_slot_we;
  logic [ARSlotW-1:0]   ar_slot_widx;
  logic [31:0]          ar_slot_push_row, ar_slot_push_col;
  logic                 ar_slot_r_en;
  logic                 ar_slot_r_last;
  logic [ARSlotW-1:0]   ar_slot_ridx;
  logic [31:0]          ar_slot_ntake;
  logic                 ar_hold_q;
  logic [ARSlotW-1:0]   ar_hold_slot_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ar_hold_q <= 1'b0;
      ar_hold_slot_q <= '0;
    end else if (state_q == ST_IDLE && start_i) begin
      ar_hold_q <= 1'b0;
      ar_hold_slot_q <= '0;
    end else if (axi_req_d.ar_valid) begin
      if (axi_resp_s.ar_ready) ar_hold_q <= 1'b0;
      else if (!ar_hold_q) begin
        ar_hold_q <= 1'b1;
        ar_hold_slot_q <= SplitArId ? ARSlotW'(axi_req_d.ar.id - ArIdBase) : '0;
      end
    end
  end

  // Multi-byte unpack count for this R cycle. AI-X9 made the two loads the same
  // shape, so lb_n_d is now the same width as la_n_d (it was [3:0], capped at 8
  // by the deleted oct-drain) and both count elements along t.
  logic [7:0]  la_n_d;
  logic [7:0]  lb_n_d;

  // C dual-store: dual-bank combo read of C[j],C[j+1] → one W/cycle (PeLanes≥2).
  // Multi-beat: AW once with len=nbeats-1; stream W; advance j on B by stc_elem.
  // PeLanes==1 falls back to pair-hold (same bank for j and j+1).
  // Trail cursor (stc_i/stc_j) is independent of MAC (i_q/j_q): store only rows
  // whose C writes have committed; i_q==m means issue, not retirement, finished.
  localparam int unsigned RowCountW = (LimM < 2) ? 1 : $clog2(64'(LimM) + 64'd1);
  logic [RowCountW-1:0] c_rows_done_q;
  // Intra-row trailing (single-row / decode jobs): the C row being computed is
  // stored pair by pair behind the MAC. `c_cols_row_q` is the row of the last C
  // write and `c_cols_done_q` the number of its columns written so far (the MAC
  // writes columns in order), so a burst may cover pairs strictly below that
  // count. Only the even-n pair path trails inside a row; odd n keeps the
  // row-complete rule (AI-X8 kept its single/pair transition out of the MAC).
  logic [RowCountW-1:0] c_cols_row_q;
  logic [31:0]          c_cols_done_q;
  logic        c_pair_hold_q, c_pair_hold_d;
  logic [31:0] c_lo_q;
  logic        c_lo_we_d;
  logic [8:0]  stc_w_left_q, stc_w_left_d;  // remaining W beats (1..256)
  logic [8:0]  w_fetch_q;                  // raw beats captured for the open plan
  logic [31:0] w_column_q;                 // stc_j_q + (w_fetch_q << wsh_q), kept incrementally
  logic        w_fetch_needed;
  logic [15:0] stc_elem_q, stc_elem_d;      // elements covered by open AW
  logic [15:0] stc_n_d;                     // elements retired on B
  logic [31:0] stc_i_q, stc_j_q;            // store cursor (row/col)
  logic        stc_i_en, stc_j_en;          // advance store cursor this cycle
  logic [31:0] stc_i_d, stc_j_d;
  localparam bit DualCRead = (PeLanes >= 2);
  // Wide C store (V1/V2): on a bus wider than 64 bits a C beat can carry
  // DataWidth/32 consecutive columns (read from as many distinct banks) instead of
  // one 8-byte pair. Taken per job when the row pitch keeps every row base beat-
  // aligned (n % StoreWordsMax == 0 and ptr_c aligned); otherwise the pair path.
  // Words per beat are a shift (wsh: 1 = pair, StoreShMax = wide), so the 64-bit
  // path is arithmetically the pre-change one.
  localparam int unsigned StoreWordsMax = (DataWidth >= 64) ? DataWidth / 32 : 2;
  localparam int unsigned StoreShMax    = $clog2(StoreWordsMax);
  localparam int unsigned StoreShW      = (StoreShMax > 1) ? $clog2(StoreShMax + 1) : 1;
  localparam bit          WideCStore    = DualCRead && (StoreWordsMax > 2) && (PeLanes >= StoreWordsMax);
  logic [StoreShW-1:0] wsh_q;      // words-per-beat shift for this job's C store
  logic                wide_c_q;   // this job's rows are beat-aligned: use the wide store

  // ---- Banked A/B tile ports ----
  logic                 a_r_req  [PeLanes];
  logic [OperandBankAddrW-1:0] a_r_addr [PeLanes];
  logic [7:0]           a_r_data [PeLanes];
  logic                 a_w_req  [PeLanes];
  logic [OperandBankAddrW-1:0] a_w_addr [PeLanes];
  logic [7:0]           a_w_data [PeLanes];

  logic                 b_r_req  [OutCols][PeLanes];
  logic [OperandBankAddrW-1:0] b_r_addr [OutCols][PeLanes];
  logic [7:0]           b_r_data [OutCols][PeLanes];
  logic                 b_w_req  [OutCols][PeLanes];
  logic [OperandBankAddrW-1:0] b_w_addr [OutCols][PeLanes];
  logic [7:0]           b_w_data [OutCols][PeLanes];
  // AI-X9: the I3 same-bank multi-write ports (w2..w8) are gone. They existed
  // only because a row-major B burst ran along j and therefore landed a whole
  // beat in ONE bank. k-major B spreads a beat across PeLanes banks at one
  // address each, so 1W is enough -- same as A.

  // C multi-bank (bank = j % PeLanes). Dual concurrent reads for pair-store:
  // j and j+1 always hit different banks when PeLanes >= 2 (live: 128).
  logic                 c_r0_req, c_r1_req, c_w_req;
  // Extra C write ports for output columns 1..OutCols-1 (column 0 uses c_w_*).
  // Consecutive columns land in distinct banks (OutCols <= PeLanes), so every
  // bank sees at most one writer per cycle.
  logic                 c_wx_req  [OutCols];
  logic [LaneW-1:0]     c_wx_bank [OutCols];
  logic [BankAddrW-1:0] c_wx_addr [OutCols];
  logic [31:0]          c_wx_data [OutCols];
  logic [LaneW-1:0]     c_r0_bank, c_r0_store_bank, c_r1_bank, c_w_bank;
  logic [BankAddrW-1:0] c_r0_addr, c_r1_addr, c_w_addr;
  logic [31:0]          c_r0_data, c_r1_data, c_w_data;
  logic [31:0]          c_r_data_b [PeLanes];
  // Wide-store read ports for columns 2..StoreWordsMax-1 (0 and 1 are c_r0/c_r1).
  logic                 c_rx_req  [StoreWordsMax];
  logic [LaneW-1:0]     c_rx_bank [StoreWordsMax];
  logic [BankAddrW-1:0] c_rx_addr [StoreWordsMax];
  logic [31:0]          c_rx_data [StoreWordsMax];
  logic                 c_wp_req  [PeLanes];
  logic [BankAddrW-1:0] c_wp_addr [PeLanes];
  logic [31:0]          c_wp_data [PeLanes];
  always_comb begin
    for (int unsigned p = 0; p < PeLanes; p++) begin
      c_wp_req[p]  = c_w_req && (c_w_bank == LaneW'(p));
      c_wp_addr[p] = c_w_addr;
      c_wp_data[p] = c_w_data;
      for (int unsigned g = 1; g < OutCols; g++)
        if (c_wx_req[g] && c_wx_bank[g] == LaneW'(p)) begin
          c_wp_req[p]  = 1'b1;
          c_wp_addr[p] = c_wx_addr[g];
          c_wp_data[p] = c_wx_data[g];
        end
    end
  end
  // Alias for single-element paths (single store / MAC write uses r0)
  logic                 c_r_req;
  logic [LaneW-1:0]     c_r_bank;
  logic [BankAddrW-1:0] c_r_addr;
  logic [31:0]          c_r_data;
  assign c_r_req  = c_r0_req;
  assign c_r_bank = c_r0_bank;
  assign c_r_addr = c_r0_addr;
  assign c_r_data = c_r0_data;

  // r23: operand words are read one cycle before they are packed. The issue
  // cursors advance on the read; the read stage carries the facts the
  // packing, dot tags and seed read need.
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
  localparam int unsigned OperandReadLatency = 0;
`else
  localparam int unsigned OperandReadLatency = 1;
`endif
  logic rd_v_q, rd_ph_q, rd_first_q, rd_last_q;
  logic [31:0] rd_t_q, rd_i_q, rd_j_q;
  for (genvar p = 0; p < int'(PeLanes); p++) begin : gen_a_banks
    g6lc_ai_tile_sram #(
        .NumWords (OperandWordsA),
        .DataWidth(8),
        .NumPorts (2),
        .ImplKey  ("g6lc_ai_tile_a"),
        .ReadLatency(OperandReadLatency)
    ) i_tile_a (
        .clk_i, .rst_ni, .testmode_i,
        .r_req_i (a_r_req[p]), .r_addr_i(a_r_addr[p]), .r_data_o(a_r_data[p]),
        .w_req_i (a_w_req[p]), .w_addr_i(a_w_addr[p]), .w_data_i(a_w_data[p]),
        .w2_req_i(1'b0), .w2_addr_i('0), .w2_data_i('0),
        .w3_req_i(1'b0), .w3_addr_i('0), .w3_data_i('0),
        .w4_req_i(1'b0), .w4_addr_i('0), .w4_data_i('0),
        .w5_req_i(1'b0), .w5_addr_i('0), .w5_data_i('0),
        .w6_req_i(1'b0), .w6_addr_i('0), .w6_data_i('0),
        .w7_req_i(1'b0), .w7_addr_i('0), .w7_data_i('0),
        .w8_req_i(1'b0), .w8_addr_i('0), .w8_data_i('0)
    );
  end

  for (genvar g = 0; g < int'(OutCols); g++) begin : gen_b_grp
  for (genvar p = 0; p < int'(PeLanes); p++) begin : gen_b_banks
    g6lc_ai_tile_sram #(
        .NumWords (OperandWordsBGrp),
        .DataWidth(8),
        .NumPorts (2),  // AI-X9: 1R1W, same as A (was 8 for the oct drain)
        .ImplKey  ("g6lc_ai_tile_b"),
        .ReadLatency(OperandReadLatency)
    ) i_tile_b (
        .clk_i, .rst_ni, .testmode_i,
        .r_req_i (b_r_req[g][p]), .r_addr_i(b_r_addr[g][p]), .r_data_o(b_r_data[g][p]),
        .w_req_i (b_w_req[g][p]), .w_addr_i(b_w_addr[g][p]), .w_data_i(b_w_data[g][p]),
        .w2_req_i(1'b0), .w2_addr_i('0), .w2_data_i('0),
        .w3_req_i(1'b0), .w3_addr_i('0), .w3_data_i('0),
        .w4_req_i(1'b0), .w4_addr_i('0), .w4_data_i('0),
        .w5_req_i(1'b0), .w5_addr_i('0), .w5_data_i('0),
        .w6_req_i(1'b0), .w6_addr_i('0), .w6_data_i('0),
        .w7_req_i(1'b0), .w7_addr_i('0), .w7_data_i('0),
        .w8_req_i(1'b0), .w8_addr_i('0), .w8_data_i('0)
    );
  end
  end

  for (genvar p = 0; p < int'(PeLanes); p++) begin : gen_c_banks
    g6lc_ai_tile_sram #(
        .NumWords (BankWords),
        .DataWidth(32),
        .NumPorts (2),
        .ImplKey  ("g6lc_ai_tile_c")
    ) i_tile_c (
        .clk_i, .rst_ni, .testmode_i,
        // Multi-read: r0/r1 (pair j, j+1) and the wide-store ports select
        // different banks (consecutive columns, StoreWordsMax <= PeLanes).
        .r_req_i (c_rp_req[p]),
        .r_addr_i(c_rp_addr[p]),
        .r_data_o(c_r_data_b[p]),
        .w_req_i (c_wp_req[p]),
        .w_addr_i(c_wp_addr[p]),
        .w_data_i(c_wp_data[p]),
        .w2_req_i(1'b0), .w2_addr_i('0), .w2_data_i('0),
        .w3_req_i(1'b0), .w3_addr_i('0), .w3_data_i('0),
        .w4_req_i(1'b0), .w4_addr_i('0), .w4_data_i('0),
        .w5_req_i(1'b0), .w5_addr_i('0), .w5_data_i('0),
        .w6_req_i(1'b0), .w6_addr_i('0), .w6_data_i('0),
        .w7_req_i(1'b0), .w7_addr_i('0), .w7_data_i('0),
        .w8_req_i(1'b0), .w8_addr_i('0), .w8_data_i('0)
    );
  end

  // Genvar per-bank C-SRAM read routing + 8-lane fanout tree (eliminates 64-load
  // procedural `always_comb` bundle at L1356 -> <=11.5 FO4!)
  logic                 c_rp_req  [PeLanes];
  logic [BankAddrW-1:0] c_rp_addr [PeLanes];
  localparam int unsigned CRP_GRP = (PeLanes + 7) / 8;
  logic                 cr0_rq_g [CRP_GRP], cr1_rq_g [CRP_GRP];
  logic [LaneW-1:0]     cr0_bk_g [CRP_GRP], cr1_bk_g [CRP_GRP];
  logic [BankAddrW-1:0] cr0_ad_g [CRP_GRP], cr1_ad_g [CRP_GRP];
  for (genvar cg = 0; cg < CRP_GRP; cg++) begin : gen_crp_fan
    assign cr0_rq_g[cg] = c_r0_req;
    assign cr0_bk_g[cg] = c_r0_bank;
    assign cr0_ad_g[cg] = c_r0_addr;
    assign cr1_rq_g[cg] = c_r1_req;
    assign cr1_bk_g[cg] = c_r1_bank;
    assign cr1_ad_g[cg] = c_r1_addr;
  end
  for (genvar p = 0; p < PeLanes; p++) begin : gen_crp_bank
    localparam int CG = p / 8;
    wire hit0 = cr0_rq_g[CG] && (cr0_bk_g[CG] == LaneW'(p));
    wire hit1 = cr1_rq_g[CG] && (cr1_bk_g[CG] == LaneW'(p));
    if (StoreWordsMax <= 2) begin : gen_no_wide_rx
      assign c_rp_req[p]  = hit0 || hit1;
      assign c_rp_addr[p] = hit1 ? cr1_ad_g[CG] : cr0_ad_g[CG];
    end else begin : gen_wide_rx
      logic [StoreWordsMax-1:2] hitx;
      for (genvar gw = 2; gw < StoreWordsMax; gw++) begin : gen_hx
        assign hitx[gw] = c_rx_req[gw] && (c_rx_bank[gw] == LaneW'(p));
      end
      wire any_hx = |hitx;
      logic [BankAddrW-1:0] wx_ad;
      for (genvar ab = 0; ab < BankAddrW; ab++) begin : gen_wcol
        logic [StoreWordsMax-1:2] acol;
        for (genvar gw = 2; gw < StoreWordsMax; gw++) begin : gen_a
          assign acol[gw] = hitx[gw] & c_rx_addr[gw][ab];
        end
        assign wx_ad[ab] = |acol;
      end
      assign c_rp_req[p]  = hit0 || hit1 || any_hx;
      assign c_rp_addr[p] = any_hx ? wx_ad : (hit1 ? cr1_ad_g[CG] : cr0_ad_g[CG]);
    end
  end

  // Indexed muxes expose the parallel bank selection. Padding retains bank zero
  // for the old loop's unused index encodings; this table contains wiring only.
  localparam int unsigned CReadMuxInputs = 1 << LaneW;
  logic [31:0] c_read_mux_data [CReadMuxInputs];
  for (genvar p = 0; p < CReadMuxInputs; p++) begin : gen_c_read_mux_input
    if (p < PeLanes) assign c_read_mux_data[p] = c_r_data_b[p];
    else assign c_read_mux_data[p] = c_r_data_b[0];
  end
  // `c_r0_data` (`c_r_data`) is ONLY consumed by the C-store datapath (`w_payload_q` / `c_lo_q`),
  // NEVER by `seed_capture` (which captures `c_r_data_b[p]` per bank directly at `gen_seed_response`!).
  for (genvar b = 0; b < 32; b++) begin : gen_cr0_data_col
    logic [CReadMuxInputs-1:0] dcol;
    for (genvar p = 0; p < CReadMuxInputs; p++) begin : gen_p
      assign dcol[p] = (c_r0_store_bank == LaneW'(p)) & c_read_mux_data[p][b];
    end
    assign c_r0_data[b] = |dcol;
  end
  assign c_r1_data = c_read_mux_data[c_r1_bank];
  assign c_rx_data[0] = c_r0_data;
  if (StoreWordsMax > 1) assign c_rx_data[1] = c_r1_data;
  for (genvar w = 2; w < StoreWordsMax; w++) begin : gen_c_wide_read_mux
    assign c_rx_data[w] = c_read_mux_data[c_rx_bank[w]];
  end
  // pragma translate_off
  logic [31:0] r41_c0_ref, r41_c1_ref;
  logic [31:0] r41_cx_ref [StoreWordsMax];
  always_comb begin
    r41_c0_ref = c_r_data_b[0]; r41_c1_ref = c_r_data_b[0];
    for (int unsigned p = 1; p < PeLanes; p++) begin
      if (c_r0_bank == LaneW'(p)) r41_c0_ref = c_r_data_b[p];
      if (c_r1_bank == LaneW'(p)) r41_c1_ref = c_r_data_b[p];
    end
    for (int unsigned w = 0; w < StoreWordsMax; w++) begin
      r41_cx_ref[w] = c_r_data_b[0];
      for (int unsigned p = 1; p < PeLanes; p++)
        if (c_rx_bank[w] == LaneW'(p)) r41_cx_ref[w] = c_r_data_b[p];
    end
    r41_cx_ref[0] = r41_c0_ref;
    if (StoreWordsMax > 1) r41_cx_ref[1] = r41_c1_ref;
  end
  always @(posedge clk_i) if (rst_ni) begin
    if (c_r0_req && !seed_capture) assert (c_r0_data === r41_c0_ref) else $fatal(1, "r41 C read port 0");
    if (c_r1_req) assert (c_r1_data === r41_c1_ref) else $fatal(1, "r41 C read port 1");
    for (int unsigned w = 2; w < StoreWordsMax; w++)
      if (c_rx_req[w]) assert (c_rx_data[w] === r41_cx_ref[w]) else $fatal(1, "r41 C wide read");
  end
  // pragma translate_on


  // PE: multi-lane MAC (driven only in ST_MAC)
  logic signed [7:0] pe_a [PeLanes];
  logic signed [7:0] pe_b [OutCols][PeLanes];
  logic        [31:0] pe_a_float [PeLanes];
  logic        [31:0] pe_b_float [OutCols][PeLanes];
  logic              pe_v [PeLanes];
  logic       [31:0] pe_sum [OutCols];
  logic       [31:0] pe_sum_int [OutCols];
  logic       [31:0] pe_sum_float [OutCols];
  // Column g of the current group is a real output column (masked past n; a
  // single column in accumulate mode).
  logic              col_v [OutCols];
  logic [31:0]       cols_eff;
  assign cols_eff = acc_mode_q ? 32'd1 : 32'(OutCols);
  // Precomputed `n_minus_g_q[gg] = max(0, n - gg)` at `job_kick` eliminates 32-bit
  // `rd_j_q + gg` adder ahead of `< n` on `col_v` & `col_v_rd` (`27.15 -> <=12.5 FO4`!)
  logic [31:0] m_m0_q, n_m0_q, n_m1_q, k_m0_q, k_m1_q;
  logic [31:0] n_minus_g_q [OutCols], n_minus_grd_q [OutCols];
  logic        sp_q0, sp_q1, sp_q2;
  logic        acc_m0_q, acc_m1_q;
  logic [7:0]  jk_fan;

  logic [ColW-1:0]   grp_of [OutCols];
  for (genvar gg = 0; gg < OutCols; gg++) begin : gen_grp_col_v
    assign grp_of[gg] = col_grp(j_issue + 32'(gg));
    assign col_v[gg]  = ((gg == 0) || !acc_m0_q) && (j_issue < n_minus_g_q[gg]);
  end

  for (genvar g = 0; g < int'(OutCols); g++) begin : gen_pe_cols
    // Integer/INT4 path
    if (!DotPipeInt) begin : gen_pe_int_comb
      g6lc_ai_pe_dot #(.Lanes(PeLanes)) i_pe_int (
          .a_i     (pe_a),
          .b_i     (pe_b[g]),
          .valid_i (pe_v),
          .numfmt_i(numfmt_q),
          .sum_o   (pe_sum_int[g])
      );
    end else begin : gen_pe_int_pipe_only
      assign pe_sum_int[g] = '0;
    end

    // Floating path (FP8/FP16/BF16/FP32) — combinational baseline
    g6lc_ai_pe_dot_float #(.Lanes(PeLanes)) i_pe_float (
        .a_i     (pe_a_float),
        .b_i     (pe_b_float[g]),
        .valid_i (pe_v),
        .numfmt_i(numfmt_q),
        .sum_o   (pe_sum_float[g]),
        .flags_o ()
    );
  end

  // Pipelined dot-product handshake (float and/or int pipes).
  // dot_start is asserted with each MAC issue; dot_sum/dot_first/... are valid
  // DOT_LATENCY-1 cycles later, matching dot_valid_o.  DOT_LATENCY is the
  // dot product's registered Latency plus the one-cycle output register.
  // Both pipes have the same Latency, so one metadata pipe serves either.
  localparam bit DotPipeAny = DotPipeFloat || DotPipeInt;
  localparam int unsigned DOT_LATENCY = DotPipeAny ?
      ($clog2(PeLanes < 1 ? 1 : PeLanes) + 6) : 1;

  logic dot_start;
  logic dot_valid;
  logic [31:0] dot_sum [OutCols];
  logic        dot_valid_f, dot_valid_i;
  logic [31:0] dot_sum_f [OutCols];
  logic [31:0] dot_sum_i [OutCols];
  logic        dot_cv_out [OutCols];
  logic dot_first_out, dot_last_out, dot_ph_out;
  logic [31:0] dot_i_out, dot_j_out;
  logic dot_first_issue, dot_last_issue;
  logic [31:0] dot_i_issue, dot_j_issue;
  logic pe_float_en;
  logic dot_pipe_en;
  // F0b-2: outstanding dot-product transactions so the MAC does not exit before
  // all pipelined results have returned and their C writes have been issued.
  logic [$clog2(PeLanes)+4:0] dot_pending_q;

  generate
    if (DotPipeFloat) begin : gen_dot_pipe_float
      logic dot_valid_col [OutCols];
      for (genvar g = 0; g < int'(OutCols); g++) begin : gen_dot_pipe_fcols
        g6lc_ai_pe_dot_float_pipe #(.Lanes(PeLanes)) i_pe_float_pipe (
            .clk_i    (clk_i),
            .rst_ni   (rst_ni),
            .start_i  (dot_start && pe_float_en),
            .a_i      (pe_a_float),
            .b_i      (pe_b_float[g]),
            .valid_i  (pe_v),
            .numfmt_i (numfmt_q),
            .sum_o    (dot_sum_f[g]),
            .flags_o  (),
            .valid_o  (dot_valid_col[g])
        );
      end
      // All column pipes share start and latency; column 0 is the handshake.
      assign dot_valid_f = dot_valid_col[0];
    end else begin : gen_dot_float_off
      assign dot_valid_f = 1'b0;
      always_comb for (int unsigned g = 0; g < OutCols; g++) dot_sum_f[g] = '0;
    end

    if (DotPipeInt) begin : gen_dot_pipe_int
      logic dot_valid_col_i [OutCols];
      for (genvar g = 0; g < int'(OutCols); g++) begin : gen_dot_pipe_icols
        g6lc_ai_pe_dot_pipe #(.Lanes(PeLanes)) i_pe_int_pipe (
            .clk_i    (clk_i),
            .rst_ni   (rst_ni),
            .start_i  (dot_start && !pe_float_en),
            .a_i      (pe_a),
            .b_i      (pe_b[g]),
            .valid_i  (pe_v),
            .numfmt_i (numfmt_q),
            .sum_o    (dot_sum_i[g]),
            .valid_o  (dot_valid_col_i[g])
        );
      end
      assign dot_valid_i = dot_valid_col_i[0];
    end else begin : gen_dot_int_off
      assign dot_valid_i = 1'b0;
      always_comb for (int unsigned g = 0; g < OutCols; g++) dot_sum_i[g] = '0;
    end

    if (DotPipeAny) begin : gen_dot_pipe
      // Static per job (numfmt_q is latched at start): the format select.
      assign dot_valid = pe_float_en ? dot_valid_f : dot_valid_i;
      always_comb for (int unsigned g = 0; g < OutCols; g++)
        dot_sum[g] = pe_float_en ? dot_sum_f[g] : dot_sum_i[g];

      logic [DOT_LATENCY-1:0] dot_first_pipe, dot_last_pipe, dot_ph_pipe;
      logic [DOT_LATENCY-1:0][31:0] dot_i_pipe, dot_j_pipe;
      logic [DOT_LATENCY-1:0][OutCols-1:0] dot_cv_pipe;
      logic [OutCols-1:0] col_v_vec;
      always_comb for (int unsigned g = 0; g < OutCols; g++) col_v_vec[g] = col_v_rd[g];

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          dot_first_pipe <= '0;
          dot_last_pipe  <= '0;
          dot_ph_pipe    <= '0;
          dot_i_pipe     <= '0;
          dot_j_pipe     <= '0;
          dot_cv_pipe    <= '0;
        end else begin
          dot_first_pipe <= {dot_first_pipe[DOT_LATENCY-2:0],
                             dot_start ? dot_first_issue : 1'b0};
          dot_last_pipe  <= {dot_last_pipe[DOT_LATENCY-2:0],
                             dot_start ? dot_last_issue : 1'b0};
          dot_ph_pipe    <= {dot_ph_pipe[DOT_LATENCY-2:0], dot_start && rd_ph_q};
          dot_i_pipe     <= {dot_i_pipe[DOT_LATENCY-2:0],
                             dot_start ? dot_i_issue : 32'd0};
          dot_j_pipe     <= {dot_j_pipe[DOT_LATENCY-2:0],
                             dot_start ? dot_j_issue : 32'd0};
          dot_cv_pipe    <= {dot_cv_pipe[DOT_LATENCY-2:0],
                             dot_start ? col_v_vec : {OutCols{1'b0}}};
        end
      end

      assign dot_first_out = dot_first_pipe[DOT_LATENCY-1];
      assign dot_last_out  = dot_last_pipe[DOT_LATENCY-1];
      assign dot_ph_out    = dot_ph_pipe[DOT_LATENCY-1];
      assign dot_i_out     = dot_i_pipe[DOT_LATENCY-1];
      assign dot_j_out     = dot_j_pipe[DOT_LATENCY-1];
      always_comb for (int unsigned g = 0; g < OutCols; g++) dot_cv_out[g] = dot_cv_pipe[DOT_LATENCY-1][g];
    end else begin : gen_dot_float_comb
      assign dot_valid     = 1'b0;
      always_comb for (int unsigned g = 0; g < OutCols; g++) begin dot_sum[g] = '0; dot_cv_out[g] = 1'b0; end
      assign dot_first_out = 1'b0;
      assign dot_last_out  = 1'b0;
      assign dot_ph_out    = 1'b0;
      assign dot_i_out     = '0;
      assign dot_j_out     = '0;
    end
  endgenerate

  // Format selection: integer/INT4 vs floating.
  // numfmt_q is constant for a tile, so the mux is a per-job static select.
  localparam logic [2:0] AI_FMT_INT  = 3'd0;
  localparam logic [2:0] AI_FMT_INT4 = 3'd1;
  // Only dispatch to the float dot for implemented FP families
  // (FP8 E4M3/E5M2, FP16, BF16, FP32).  SP24 and reserved codes stay on the
  // integer path where the sequencer's numfmt check / descriptor grant will
  // reject them before the MAC.
  // A134 cached job-static predicates (registered alongside numfmt_q at start_i):
  // removes 11.0 FO4 (pe_float_en 4.0 + dot_pipe_en 7.0) off seed_capture / c_r0_bank.
  logic pe_float_en_q, dot_pipe_en_q;
  assign pe_float_en = pe_float_en_q;
  assign dot_pipe_en = dot_pipe_en_q;
  always_comb for (int unsigned g = 0; g < OutCols; g++)
    pe_sum[g] = pe_float_en ? pe_sum_float[g] : pe_sum_int[g];

  // ---------------------------------------------------------------------------
  // F1-F5 format scaling: bytes per element for the live numerical formats.
  // INT4 packs two elements per byte; all other live formats use the natural
  // byte width. This is a local copy so g6lc_ai_gemm_seq stays unit-testable
  // without pulling config_pkg into every backend runner.
  function automatic logic [31:0] ai_fmt_bytes();
    return g6lc_ai_island_cfg_pkg::ai_elem_bytes(numfmt_q);
  endfunction
  // Element size as a shift (0/1/2): byte<->element scaling in the datapath is a
  // shift, never a multiply or divide by the runtime element size.
  function automatic logic [1:0] ai_fmt_shift();
    return g6lc_ai_island_cfg_pkg::ai_elem_shift(numfmt_q);
  endfunction

  // Constant per-format lookup for `mac_step` (avoids variable `32'(PeLanes) >> ai_fmt_shift()` barrel!)
  always_comb begin : p_mac_step_lut
    unique case (numfmt_q)
      3'd1:             mac_step = 32'(2 * PeLanes);
      3'd5, 3'd6:       mac_step = 32'(PeLanes >> 1);
      3'd7:             mac_step = 32'(PeLanes >> 2);
      default:          mac_step = 32'(PeLanes);
    endcase
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      mac_step == ((numfmt_q == 3'd1) ? 32'(2 * PeLanes) : (32'(PeLanes) >> ai_fmt_shift())));
  // pragma translate_on

  // F1: bytes in one operand row (k elements). This is the bound the LOAD states
  // run to; ST_MAC still bounds against k_q in elements. For INT8 the two are
  // equal, which is why the INT8 path is bit-identical.
  assign k_bytes = fmt_row_bytes(k_q);

  // Row pitch of the operand banks for this job (see the flat-panel note above).
  // The arithmetic is g6lc_ai_island_cfg_pkg's flat-panel functions, proven bounded
  // in corev_apu/ai_island/formal/g6lc_ai_gemm_flat_props.sv.
  // Constant-threshold `cap_ok_c` + thermometer `pitch_sh_c` (`ALGORITHMS-EXPERTS` Part XII:
  // `(rows << pitch_sh(k_bytes)) <= BankWords` <==> `(rows == 0) || OR_{s=0..MaxS} (k_bytes <= PeLanes<<s && rows <= BankWords>>s)`
  // — ZERO `ai_clz32` and ZERO 64-bit variable `<< pitch_sh` barrel shifter -> `39.20 -> <=11.5 FO4`!)
  logic [PitchShW-1:0] pitch_sh_c, pitch_sh_q;
  logic                cap_ok_c;
  logic [31:0]         n_grp_c;
  assign n_grp_c = (n_m0_q + 32'(OutCols) - 32'd1) >> ColShift;

`ifdef G6LC_MUT_AI_PITCH_OFF1
  assign pitch_sh_c = PitchShW'(g6lc_ai_island_cfg_pkg::ai_flat_pitch_shift(k_bytes, LaneShift));
  assign cap_ok_c   = (k_m0_q[31:16] == 16'd0) &&
                      g6lc_ai_island_cfg_pkg::ai_flat_fits(n_grp_c, pitch_sh_c, OperandWordsBGrp) &&
                      g6lc_ai_island_cfg_pkg::ai_flat_fits(m_m0_q,  pitch_sh_c, OperandWordsA);
`else
  // Thermometer `pitch_sh_c` over `s = 0 .. (1<<PitchShW)-2` (for legal jobs `pitch_sh < (1<<PitchShW)`):
  localparam int unsigned PS_MAX = (1 << PitchShW) - 1;
  logic [PS_MAX-1:0] kb_gt_step;
  for (genvar gs = 0; gs < PS_MAX; gs++) begin : gen_ps_therm
    if ((LaneShift + gs) >= 32) begin : g_hi
      assign kb_gt_step[gs] = 1'b0;
    end else begin : g_lo
      localparam logic [31:0] KB_THR = 32'd1 << (LaneShift + gs);
      assign kb_gt_step[gs] = (k_bytes > KB_THR);
    end
  end
  always_comb begin : p_ps_enc
    pitch_sh_c = '0;
    for (int unsigned gs = 0; gs < PS_MAX; gs++) begin
      if (kb_gt_step[gs]) pitch_sh_c = PitchShW'(gs + 1);
    end
  end

  localparam int unsigned MAX_SA = $clog2((OperandWordsA    < 2) ? 2 : OperandWordsA);
  localparam int unsigned MAX_SB = $clog2((OperandWordsBGrp < 2) ? 2 : OperandWordsBGrp);
  logic [MAX_SA:0] fit_a_s;
  logic [MAX_SB:0] fit_b_s;
  wire  [31:0]     kb_fit_w = fmt_row_bytes(k_m0_q);
  for (genvar sa = 0; sa <= MAX_SA; sa++) begin : gen_fit_a
    localparam logic [63:0] KB_LIM = 64'(PeLanes) << sa;
    localparam logic [31:0] RW_LIM = 32'(OperandWordsA >> sa);
    wire kb_ok = (KB_LIM >= 64'h1_0000_0000) ? 1'b1 : (kb_fit_w <= KB_LIM[31:0]);
    assign fit_a_s[sa] = kb_ok && (m_m0_q <= RW_LIM);
  end
  for (genvar sb = 0; sb <= MAX_SB; sb++) begin : gen_fit_b
    localparam logic [63:0] KB_LIM = 64'(PeLanes) << sb;
    localparam logic [31:0] RW_LIM = 32'(OperandWordsBGrp >> sb);
    wire kb_ok = (KB_LIM >= 64'h1_0000_0000) ? 1'b1 : (kb_fit_w <= KB_LIM[31:0]);
    assign fit_b_s[sb] = kb_ok && (n_grp_c <= RW_LIM);
  end
  wire fit_a_ok = (m_m0_q  == 32'd0) || (|fit_a_s);
  wire fit_b_ok = (n_grp_c == 32'd0) || (|fit_b_s);
  assign cap_ok_c = (k_m0_q[31:16] == 16'd0) && fit_b_ok && fit_a_ok;
`endif

  // pragma translate_off
  int unsigned g6lc_ai_pitch_eq;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) g6lc_ai_pitch_eq <= 0;
    else begin
      g6lc_ai_pitch_eq <= g6lc_ai_pitch_eq + 1;
`ifndef G6LC_MUT_AI_PITCH_OFF1
      if (cap_ok_c) begin
        assert (pitch_sh_c == PitchShW'(g6lc_ai_island_cfg_pkg::ai_flat_pitch_shift_ref(k_bytes, LaneShift)))
          else $error("g6lc_ai_gemm_seq: pitch_eq mismatch %0d != %0d",
                      pitch_sh_c, g6lc_ai_island_cfg_pkg::ai_flat_pitch_shift_ref(k_bytes, LaneShift));
      end
      assert (cap_ok_c == ((k_q <= 32'h0000_FFFF) &&
              g6lc_ai_island_cfg_pkg::ai_flat_fits(n_grp_c, g6lc_ai_island_cfg_pkg::ai_flat_pitch_shift(k_bytes, LaneShift), OperandWordsBGrp) &&
              g6lc_ai_island_cfg_pkg::ai_flat_fits(m_q,     g6lc_ai_island_cfg_pkg::ai_flat_pitch_shift(k_bytes, LaneShift), OperandWordsA)))
        else $error("g6lc_ai_gemm_seq: cap_ok_c equiv mismatch");
`endif
    end
  end
  final $display("[equiv] g6lc_ai_gemm_seq pitch_eq: checked=%0d", g6lc_ai_pitch_eq);
  // pragma translate_on

  // F0b-2: the accumulator is now fed from the PIPELINE register, so
  // `mac_acc_next` is a function of state (sum_q, acc_q) rather than of the
  // live combinational tree output. The cycle-accurate expression:
  //   sum_q   is pe_sum from one cycle ago
  //   first_q is (t_q == 0) from one cycle ago, i.e. a new element
  //   acc_q   is the running sum after the previous drain
  //   acc_d   = (first_q ? '0 : acc_q) + sum_q
  //
  // This is the structural pipeline. Timing closure (depth, retiming,
  // placement) is sv-timing's job later; this is just the state-machine split.
  //
  // Bit-identical to the previous pe_acc_out only if the pipeline is empty at
  // the start and the FSM drains before changing state.
  // purpose is structural: `acc_q <= acc_q + tree` is a recurrence, so a
  // pipeline register cannot be placed on `acc_o` without feeding a stale
  // `acc_i` back into the next step and silently dropping terms. Splitting the
  // reduction (a pure function) from the accumulator (state) puts the register
  // site inside this module, where the sequencer can also delay the matching
  // C-write address and the element's first/last flags.
  //
  // F0b-2 replaces this with:
  //   sum_q <= pe_sum;  acc_d = (first_q ? '0 : acc_q) + sum_q;
  // plus delayed i/j for the C write and a one-cycle drain before leaving
  // ST_MAC. Landing that needs its own verification pass: the C-write port is
  // shared with the trail-store path in ST_MAC, so moving the MAC write one
  // cycle later changes that arbitration.
  logic [31:0] mac_acc_next [OutCols];
  logic [36:0] mac_fp32_add [OutCols];
  // Float tiles accumulate with RNE FP32 addition; integer tiles with i32 add.
  // Timing note: fp32_add is a combinational decode/align/add/normalise block.
  // Together with the multi-byte gather mux it lengthens the MAC combinational
  // path vs the integer path. A future pass should either retime it around the
  // existing one-cycle pe_sum -> acc_q pipeline or pipeline fp32_add itself;
  // this is not a throughput change and does not affect the load/store FSM.
  // Accumulate mode: the first partial of an element is added onto the C word
  // that ST_LC placed in the tile (read on port r0 in the drain cycle) instead of
  // starting from zero, so a K-split chained through C is one ordered reduction.
  logic [31:0] mac_seed_q [2];
  logic seed_capture, seed_set, issue_now, issue_sum_now;
  logic [31:0] seed_i, seed_j;
  // The seed (accumulate mode) belongs to column 0: accumulate jobs run one
  // column at a time, so no other column ever needs it.
  // Read C alongside the incoming partial, one edge before accumulation.
  // The seed and sum/first/i/j enter their registers on the SAME edge. This
  // cuts bank-address/decode/read from FP addition without moving its recurrence
  // or changing dot-product latency. In pipelined mode use the returning tag,
  // never the live issue cursor (which can be several output elements ahead).
  // r21: the combinational-dot arm reads the live cursor facts directly
  // (sum_*_d equal them whenever an issue happens), so the seed read does
  // not depend on the issue bundle.
  assign seed_capture = state_q == ST_MAC && acc_mode_q &&
      (dot_pipe_en ? (dot_valid && dot_first_out) : (rd_v_q && rd_first_q));
  assign seed_i = dot_pipe_en ? dot_i_out : rd_i_q;
  assign seed_j = dot_pipe_en ? dot_j_out : rd_j_q;
  assign seed_set = dot_pipe_en ? dot_ph_out : rd_ph_q;
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      !dot_pipe_en |-> (seed_capture == (state_q == ST_MAC && acc_mode_q && sum_v_d && sum_first_d)) &&
                       (!sum_v_d || (seed_i == sum_i_d && seed_j == sum_j_d)));
  // pragma translate_on
  // Register each seed response at its C-bank boundary, before the bank mux.
  // Store reads keep their existing combinational port and one-beat-per-cycle
  // fetch contract. Only first partials consume a seed, on the next edge; a
  // later read may therefore reuse this bank after that edge.
  logic [31:0] c_seed_data_q [PeLanes];
  logic [LaneW-1:0] seed_bank_q [2];
  logic seed_valid_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) seed_valid_q <= 1'b0;
    else seed_valid_q <= acc_mode_q && (dot_pipe_en ? (dot_valid && dot_first_out) : sum_first_d);
  end
  // When `seed_capture` holds, `state_q == ST_MAC && acc_mode_q`, so `c_r0_bank == seed_bank_c`!
  // Using `seed_bank_c` (+ 8-lane fanout tree) directly removes 66 loads from `c_r0_bank` (`21.00 -> <=11 FO4`!)
  localparam int unsigned SD_FAN_G = (PeLanes + 7) / 8;
  logic [SD_FAN_G-1:0]   sd_cap_g;
  logic [LaneW-1:0]      sd_bnk_g [SD_FAN_G];
  for (genvar sg = 0; sg < SD_FAN_G; sg++) begin : gen_sd_fan
    assign sd_cap_g[sg] = seed_capture;
    assign sd_bnk_g[sg] = seed_bank_c;
  end
  for (genvar p = 0; p < PeLanes; p++) begin : gen_seed_response
    localparam int SG = p / 8;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) c_seed_data_q[p] <= '0;
      else if (sd_cap_g[SG] && (sd_bnk_g[SG] == LaneW'(p)))
        c_seed_data_q[p] <= c_r_data_b[p];
    end
  end
  for (genvar s = 0; s < 2; s++) begin : gen_seed_owner
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) seed_bank_q[s] <= '0;
      else if (seed_capture && (seed_set == 1'(s))) seed_bank_q[s] <= seed_bank_c;
    end
    assign mac_seed_q[s] = c_seed_data_q[seed_bank_q[s]];
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == ST_MAC && sum_v_q |-> seed_valid_q == (sum_first_q && acc_mode_q));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q != ST_MAC && acc_mode_q && state_d == ST_MAC |-> state_q == ST_LC);
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == ST_MAC && acc_mode_q && sum_v_q && sum_first_q |->
      $past(seed_capture) && sum_i_q == $past(seed_i) && sum_j_q == $past(seed_j));
  // pragma translate_on
  // Stage 1 (sum_q valid): the base is the set's accumulator, or on the first
  // partial the seed (accumulate mode, column 0) or zero. The adders register
  // their aligned operands; the integer sum and the raw first partial (which
  // the reference publishes unadded) are registered beside them.
  // Stage 2 (s1_v_q): the normalized result updates the set's accumulator.
  for (genvar g = 0; g < OutCols; g++) begin : gen_accumulate_column
    logic [31:0] base, fp_result_bits;
    // A partial uses exactly one of the previous sum, the returning C seed,
    // or zero. Only column zero has a seed read port.
    if (g == 0) begin : gen_seeded_base
      assign base = ({32{seed_valid_q}} & mac_seed_q[sum_ph_q]) |
                    ({32{!sum_first_q}} & acc_q[sum_ph_q][g]);
    end else begin : gen_unseeded_base
      assign base = sum_first_q ? 32'd0 : acc_q[sum_ph_q][g];
    end
    if (Fp32Pipe2) begin : gen_acc_add_p3
      g6lc_ai_gemm_fp32_add_p3 i_acc_add (
        .clk_i, .rst_ni, .en_i(sum_v_q),
        .a_i(base), .b_i(sum_q[g]), .result_o(mac_fp32_add[g])
      );
    end else begin : gen_acc_add_p2
      g6lc_ai_gemm_fp32_add_p2 i_acc_add (
        .clk_i, .rst_ni, .en_i(sum_v_q),
        .a_i(base), .b_i(sum_q[g]), .result_o(mac_fp32_add[g])
      );
    end
    assign fp_result_bits = mac_fp32_add[g][31:0];
    wire [31:0] s1_int_sum_w = base + sum_q[g];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1_byp
      if (!rst_ni)      s1_bypass_q[g] <= 1'b0;
      else if (sum_v_q) s1_bypass_q[g] <= sum_first_q && !(g == 0 && seed_valid_q);
    end
    for (genvar b = 0; b < 4; b++) begin : gen_s1_mac_b
      logic sv_b, pf_b, s2_b, sb2_b, sb1_b;
      assign sv_b  = sum_v_q;
      assign pf_b  = pe_float_en;
      assign s2_b  = use_s2;
      assign sb2_b = s2_bypass_q[g];
      assign sb1_b = s1_bypass_q[g];
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_s1ir_b
        if (!rst_ni)   begin s1_int_q[g][b*8 +: 8] <= '0; s1_raw_q[g][b*8 +: 8] <= '0; end
        else if (sv_b) begin s1_int_q[g][b*8 +: 8] <= s1_int_sum_w[b*8 +: 8]; s1_raw_q[g][b*8 +: 8] <= sum_q[g][b*8 +: 8]; end
      end
      wire [7:0] fp_s2_b = sb2_b ? s2_raw_q[g][b*8 +: 8] : fp_result_bits[b*8 +: 8];
      wire [7:0] fp_s1_b = sb1_b ? s1_raw_q[g][b*8 +: 8] : fp_result_bits[b*8 +: 8];
      assign mac_acc_next[g][b*8 +: 8] = pf_b ? (s2_b ? fp_s2_b : fp_s1_b) : s1_int_q[g][b*8 +: 8];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s1_v_q <= 1'b0; s1_ph_q <= 1'b0; s1_last_q <= 1'b0;
      s1_i_q <= '0; s1_j_q <= '0; s1_cv_q <= '0;
    end else begin
      s1_v_q <= state_q == ST_MAC && sum_v_q;
      if (sum_v_q) begin
        s1_ph_q <= sum_ph_q; s1_last_q <= sum_last_q;
        s1_i_q <= sum_i_q; s1_j_q <= sum_j_q;
        for (int unsigned g = 0; g < OutCols; g++) s1_cv_q[g] <= sum_cv_q[g];
      end
    end
  end
  // r127 Fp32Pipe2 stage-2 capture: the s1 result bundle delayed one edge.
  // s1_* holds a partial's metadata for exactly the cycle its (p2) result is
  // consumed; clocking it through once more yields the same bundle on the
  // cycle the (p3) result is consumed. Unconditional so consecutive partials
  // stay aligned; only the use_s2 consumers observe it.
  assign use_s2 = Fp32Pipe2 && pe_float_en;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      s2_v_q <= 1'b0; s2_ph_q <= 1'b0; s2_last_q <= 1'b0;
      s2_i_q <= '0; s2_j_q <= '0; s2_cv_q <= '0; s2_bypass_q <= '0;
      for (int unsigned g = 0; g < OutCols; g++) s2_raw_q[g] <= '0;
    end else begin
      s2_v_q     <= s1_v_q;
      s2_ph_q    <= s1_ph_q;
      s2_last_q  <= s1_last_q;
      s2_i_q     <= s1_i_q;
      s2_j_q     <= s1_j_q;
      s2_cv_q    <= s1_cv_q;
      s2_bypass_q<= s1_bypass_q;
      for (int unsigned g = 0; g < OutCols; g++) s2_raw_q[g] <= s1_raw_q[g];
    end
  end
  // pragma translate_off
  // A set's partials are at least two edges apart, so its stage-1 result
  // always lands before the next partial reads the accumulator.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      sum_v_q && s1_v_q |-> sum_ph_q != s1_ph_q);
  // pragma translate_on

  logic span_valid, span_disjoint_a, span_disjoint_b;
  if (ReuseAEn || ReuseBEn) begin : gen_span_facts
    wire span_fmt_i4  = (numfmt_i == 3'd1);
    wire span_fmt_b16 = (numfmt_i == 3'd5) || (numfmt_i == 3'd6);
    wire span_fmt_b32 = (numfmt_i == 3'd7);
    wire [31:0] span_k_bytes_w  = span_fmt_i4  ? ((k_i + 32'd1) >> 1)
                                : span_fmt_b16 ? (k_i << 1)
                                : span_fmt_b32 ? (k_i << 2) : k_i;
    wire [31:0] span_stride_a_w = span_fmt_i4  ? (({16'd0, lda_i} + 32'd1) >> 1)
                                : span_fmt_b16 ? ({16'd0, lda_i} << 1)
                                : span_fmt_b32 ? ({16'd0, lda_i} << 2) : {16'd0, lda_i};
    wire [31:0] span_stride_b_w = span_fmt_i4  ? (({16'd0, ldb_i} + 32'd1) >> 1)
                                : span_fmt_b16 ? ({16'd0, ldb_i} << 1)
                                : span_fmt_b32 ? ({16'd0, ldb_i} << 2) : {16'd0, ldb_i};
    g6lc_ai_gemm_span #(.AddrWidth(AddrWidth)) i_span (
      .clk_i, .rst_ni, .start_i(state_q == ST_IDLE && start_i),
      .m_i, .n_i,
      .k_bytes_i(span_k_bytes_w),
      .stride_a_i(span_stride_a_w),
      .stride_b_i(span_stride_b_w),
      .ldc_i(ldc_i == 0 ? n_i : 32'(ldc_i)),
      .pa_i(ptr_a_i), .pb_i(ptr_b_i), .pc_i(ptr_c_i),
      .valid_o(span_valid), .disjoint_a_o(span_disjoint_a), .disjoint_b_o(span_disjoint_b)
    );
    // pragma translate_off
    always @(posedge clk_i) if (rst_ni && state_q == ST_PREP && span_valid) begin
      logic [31:0] sa, sb, sc;
      logic [AddrWidth:0] ea, eb, ec;
      sa = (m_q - 32'd1) * fmt_row_bytes({16'd0, lda_q}) + k_bytes;
      sb = (n_q - 32'd1) * fmt_row_bytes({16'd0, ldb_q}) + k_bytes;
      sc = ((m_q - 32'd1) * ldc_eff + n_q) << 2;
      ea = {1'b0, pa_q} + (AddrWidth+1)'(sa);
      eb = {1'b0, pb_q} + (AddrWidth+1)'(sb);
      ec = {1'b0, pc_q} + (AddrWidth+1)'(sc);
      assert (span_disjoint_a == (!ea[AddrWidth] && !ec[AddrWidth] &&
          ({1'b0, pc_q} >= ea || {1'b0, pa_q} >= ec))) else $fatal(1, "SPAN_A_EQ");
      assert (span_disjoint_b == (!eb[AddrWidth] && !ec[AddrWidth] &&
          ({1'b0, pc_q} >= eb || {1'b0, pb_q} >= ec))) else $fatal(1, "SPAN_B_EQ");
    end
    // pragma translate_on
  end else begin : gen_no_span_facts
    assign span_valid = 1'b1;
    assign span_disjoint_a = 1'b0;
    assign span_disjoint_b = 1'b0;
  end
  logic reuse_b_skip_q, reuse_b_safe;
  // Row base of the B panel in the operand bank: 0, or the slot's half when the
  // resident-B directory placed this job's panel in a slot (see gen_reuse_b).
  logic [OperandBankAddrW-1:0] b_base_q;
  if (ReuseBEn) begin : gen_reuse_b
    localparam int unsigned SlotsB     = (ReuseBSlots < 1) ? 1 : ReuseBSlots;
    // Slot words are group-local (each column group holds 1/OutCols of a panel).
    localparam int unsigned SlotWordsB = OperandWordsBGrp / SlotsB;
    localparam int unsigned SlotW      = (SlotsB > 1) ? $clog2(SlotsB) : 1;
    logic [SlotsB-1:0] valid_q, big_q, hit_vec;
    logic cacheable_q, invalidated_q, hit_any;
    logic [AddrWidth-1:0] ptr_q [SlotsB];
    logic [DimW-1:0] n_saved_q [SlotsB];
    logic [15:0]     k_saved_q [SlotsB];
    logic [15:0]     ldb_saved_q [SlotsB];
    logic [2:0]      fmt_q [SlotsB];
    logic [31:0]     epoch_q [SlotsB];
    logic [SlotW-1:0] cur_q, victim_q, hit_idx;
    logic [31:0] job_epoch_q;
    logic geometry_ok, disjoint, response_error, small_c;

    // The incoming job's key against every slot; the first hit wins (keys are
    // unique per slot because a slot is invalidated before it is refilled).
    always_comb begin
      hit_idx = '0;
      for (int unsigned s = 0; s < SlotsB; s++)
        hit_vec[s] = valid_q[s] && ptr_q[s] == ptr_b_i &&
                     32'(n_saved_q[s]) == n_i && 32'(k_saved_q[s]) == k_i &&
                     ldb_saved_q[s] == ldb_i && fmt_q[s] == numfmt_i &&
                     epoch_q[s] == reuse_b_epoch_i;
      for (int s = SlotsB - 1; s >= 0; s--)
        if (hit_vec[s]) hit_idx = SlotW'(s);
    end
    assign hit_any = |hit_vec;
    // Fits one slot at this job's pitch; otherwise the panel takes the whole bank.
    assign small_c = SlotsB > 1 && g6lc_ai_island_cfg_pkg::ai_slot_small(n_grp_c, pitch_sh_c, SlotWordsB);
    // Slot bases are an elaboration-time table (one constant per slot, the
    // package's slot * words identity) selected by the slot index.
    logic [OperandBankAddrW-1:0] slot_base_tab [SlotsB];
    logic [OperandBankAddrW-1:0] slot_base_c;
    for (genvar s = 0; s < SlotsB; s++) begin : gen_slot_base_tab
      assign slot_base_tab[s] = OperandBankAddrW'(64'(s) * 64'(SlotWordsB));
    end
    assign slot_base_c = slot_base_tab[cur_q];
    // pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        slot_base_c == OperandBankAddrW'(g6lc_ai_island_cfg_pkg::ai_slot_base(cur_q, SlotWordsB)));
    // pragma translate_on

    assign geometry_ok = m_q > 0 && m_q <= LimM && n_q > 0 && n_q <= LimN &&
                         k_q > 0 && cap_ok_c && ldb_q >= k_q[15:0] &&
                         numfmt_q inside {3'd0, 3'd1, 3'd3, 3'd4, 3'd5, 3'd6, 3'd7};
    assign disjoint = span_valid && span_disjoint_b;
    // Combinational, not `cacheable_q`: the skip is now decided in ST_CHK too
    // (when A is also resident) and `cacheable_q` is still clear at that point.
    // The job's shape and pointers are latched at start and do not move, so this
    // is the same value `cacheable_q` carries from ST_CHK onward.
    assign reuse_b_safe = geometry_ok && disjoint && !invalidated_q;
    assign response_error = (axi_resp_s.r_valid && axi_req_d.r_ready && axi_resp_s.r.resp[1]) ||
                            (axi_resp_s.b_valid && axi_req_d.b_ready && axi_resp_s.b.resp[1]);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        valid_q <= '0;
        big_q <= '0;
        cacheable_q <= 1'b0;
        invalidated_q <= 1'b0;
        for (int unsigned s = 0; s < SlotsB; s++) begin
          ptr_q[s] <= '0;
          n_saved_q[s] <= '0;
          k_saved_q[s] <= '0;
          ldb_saved_q[s] <= '0;
          fmt_q[s] <= '0;
          epoch_q[s] <= '0;
        end
        cur_q <= '0;
        victim_q <= '0;
        b_base_q <= '0;
        job_epoch_q <= '0;
        reuse_b_skip_q <= 1'b0;
        pmu_reuse_b_hit_o <= 1'b0;
      end else begin
        if (state_q == ST_IDLE && start_i) begin
          job_epoch_q <= reuse_b_epoch_i;
          reuse_b_skip_q <= reuse_b_i && hit_any;
          // The job owns the slot it hit, else the round-robin victim; that slot's
          // key is dropped now (its rows are rewritten unless the skip is taken)
          // and re-established at ST_DONE with this job's key.
          cur_q <= hit_any ? hit_idx : victim_q;
          valid_q[hit_any ? hit_idx : victim_q] <= 1'b0;
          cacheable_q <= 1'b0;
          invalidated_q <= 1'b0;
          pmu_reuse_b_hit_o <= 1'b0;
        end
        if (state_q == ST_CHK) begin
          cacheable_q <= geometry_ok && disjoint;
          // Placement: a panel that fits a slot lives at the slot's half; a bigger
          // one takes the whole bank and evicts every other slot. A small panel
          // landing next to a "big" resident also evicts it (they overlap).
          if (small_c) begin
            b_base_q <= slot_base_c;
            big_q[cur_q] <= 1'b0;
            for (int unsigned s = 0; s < SlotsB; s++)
              if (SlotW'(s) != cur_q && big_q[s]) valid_q[s] <= 1'b0;
          end else begin
            b_base_q <= '0;
            big_q[cur_q] <= 1'b1;
            for (int unsigned s = 0; s < SlotsB; s++)
              if (SlotW'(s) != cur_q) valid_q[s] <= 1'b0;
          end
        end
        // ST_LA -> ST_MAC is a B skip with A loaded; ST_CHK -> ST_MAC is a B
        // skip with A resident too.  Both must report, or the counter would
        // under-report exactly when the engine saved the most traffic.
        if ((state_q == ST_LA || state_q == ST_CHK) && state_d inside {ST_MAC, ST_LC})
          pmu_reuse_b_hit_o <= 1'b1;
        if (state_q == ST_DONE) begin
          valid_q[cur_q] <= cacheable_q && !invalidated_q && !err_q;
          ptr_q[cur_q] <= pb_q;
          n_saved_q[cur_q] <= n_q[DimW-1:0];
          k_saved_q[cur_q] <= k_q[15:0];
          ldb_saved_q[cur_q] <= ldb_q;
          fmt_q[cur_q] <= numfmt_q;
          epoch_q[cur_q] <= job_epoch_q;
          // Round robin after use: with two slots this is exactly LRU.
          victim_q <= (32'(cur_q) + 1 >= SlotsB) ? '0 : cur_q + SlotW'(1);
        end
        if (reuse_b_invalidate_i || response_error) begin
          valid_q <= '0;
          reuse_b_skip_q <= 1'b0;
          invalidated_q <= 1'b1;
        end
      end
    end
  end else begin : gen_no_reuse_b
    assign reuse_b_skip_q = 1'b0;
    assign reuse_b_safe = 1'b0;
    assign pmu_reuse_b_hit_o = 1'b0;
    assign b_base_q = '0;
  end

  // Resident A, the mirror of the B path above and the same recipe 16.  B
  // residency serves one weight tile against many activations; A residency
  // serves one activation tile against many weight tiles, which is the other
  // half of the workload and costs the same key registers.  N is deliberately
  // absent from the A key exactly as M is absent from the B key: neither
  // dimension addresses the tile it is excluded from.
  logic reuse_a_skip_q, reuse_a_safe;
  if (ReuseAEn) begin : gen_reuse_a
    logic valid_q, cacheable_q, invalidated_q;
    logic [AddrWidth-1:0] ptr_q;
    logic [DimW-1:0] m_saved_q;
    logic [15:0]     k_saved_q;
    logic [15:0] lda_saved_q;
    logic [2:0] fmt_q;
    logic [31:0] epoch_q, job_epoch_q;
    logic geometry_ok, disjoint, response_error;

    assign geometry_ok = m_q > 0 && m_q <= LimM && n_q > 0 && n_q <= LimN &&
                         k_q > 0 && cap_ok_c && lda_q >= k_q[15:0] &&
                         numfmt_q inside {3'd0, 3'd1, 3'd3, 3'd4, 3'd5, 3'd6, 3'd7};
    assign disjoint = span_valid && span_disjoint_a;
    // Combinational for the same reason as the B side, and here it is load
    // bearing: A's skip is decided in ST_CHK, where `cacheable_q` has just been
    // cleared by the start handshake, so keying off it would make the skip dead
    // code while the PMU still claimed a hit.
    assign reuse_a_safe = geometry_ok && disjoint && !invalidated_q;
    assign response_error = (axi_resp_s.r_valid && axi_req_d.r_ready && axi_resp_s.r.resp[1]) ||
                            (axi_resp_s.b_valid && axi_req_d.b_ready && axi_resp_s.b.resp[1]);

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        valid_q <= 1'b0;
        cacheable_q <= 1'b0;
        invalidated_q <= 1'b0;
        ptr_q <= '0;
        m_saved_q <= '0;
        k_saved_q <= '0;
        lda_saved_q <= '0;
        fmt_q <= '0;
        epoch_q <= '0;
        job_epoch_q <= '0;
        reuse_a_skip_q <= 1'b0;
        pmu_reuse_a_hit_o <= 1'b0;
      end else begin
        if (state_q == ST_IDLE && start_i) begin
          job_epoch_q <= reuse_a_epoch_i;
          reuse_a_skip_q <= reuse_a_i && valid_q && ptr_q == ptr_a_i &&
                            32'(m_saved_q) == m_i && 32'(k_saved_q) == k_i &&
                            lda_saved_q == lda_i && fmt_q == numfmt_i && epoch_q == reuse_a_epoch_i;
          valid_q <= 1'b0;
          cacheable_q <= 1'b0;
          invalidated_q <= 1'b0;
          pmu_reuse_a_hit_o <= 1'b0;
        end
        if (state_q == ST_CHK) begin
          cacheable_q <= geometry_ok && disjoint;
          // Exactly the FSM's skip condition, so the flag cannot disagree.
          if (reuse_a_skip_q && reuse_a_safe && !reuse_a_invalidate_i)
            pmu_reuse_a_hit_o <= 1'b1;
        end
        if (state_q == ST_DONE) begin
          valid_q <= cacheable_q && !invalidated_q && !err_q;
          ptr_q <= pa_q;
          m_saved_q <= m_q[DimW-1:0];
          k_saved_q <= k_q[15:0];
          lda_saved_q <= lda_q;
          fmt_q <= numfmt_q;
          epoch_q <= job_epoch_q;
        end
        if (reuse_a_invalidate_i || response_error) begin
          valid_q <= 1'b0;
          reuse_a_skip_q <= 1'b0;
          invalidated_q <= 1'b1;
          pmu_reuse_a_hit_o <= 1'b0;
        end
      end
    end
  end else begin : gen_no_reuse_a
    assign reuse_a_skip_q = 1'b0;
    assign reuse_a_safe = 1'b0;
    assign pmu_reuse_a_hit_o = 1'b0;
  end

  // I3 PMU accumulators (active while not IDLE/DONE)
  logic [31:0] pmu_r_q, pmu_w_q, pmu_cy_q;

  // A134 low-fanout replicated `state_q` mirrors (`state_m0_q..state_m3_q`, <=20 loads each!)
  // Cuts 6-8 FO4 of 120-load `state_q` fanout from `ready_o`, `mac_state`, `store_reset`, `ST_LC`, etc.!
  state_e state_m0_q, state_m1_q, state_m2_q, state_m3_q;
  state_e state_d_m01, state_d_m23;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_state_mirrors
    if (!rst_ni) begin
      state_m0_q <= ST_IDLE; state_m1_q <= ST_IDLE;
      state_m2_q <= ST_IDLE; state_m3_q <= ST_IDLE;
    end else begin
      state_m0_q <= state_d_m01; state_m1_q <= state_d_m01;
      state_m2_q <= state_d_m23; state_m3_q <= state_d_m23;
    end
  end

  assign ready_o       = (state_m0_q == ST_IDLE);
  assign done_o        = done_q;
  assign err_o         = err_q;
  assign pmu_r_beats_o = pmu_r_q;
  assign pmu_w_beats_o = pmu_w_q;
  assign pmu_cycles_o  = pmu_cy_q;

  // Scalar channel handshake mirrors (decouples PMU & FSM from 1200-bit `axi_req_d` / `read_req` / `store_req` structs!)
  logic rd_ar_valid_s, rd_r_ready_s, st_aw_valid_s, st_w_valid_s, st_b_ready_s;

  logic [3:0][31:0] pmu_phase_q;
  logic [2:0][31:0] pmu_stall_q;
  assign pmu_phase_o = pmu_phase_q;
  assign pmu_stall_o = pmu_stall_q;
  wire pmu_clr_ev = (state_m0_q == ST_IDLE) && start_i;
  wire [3:0] pmu_ph_inc = {(state_m0_q == ST_STC), (state_m0_q == ST_MAC), (state_m0_q == ST_LB),
                           ((state_m0_q == ST_LA) || (state_m0_q == ST_LC))};
  wire [2:0] pmu_st_inc = {(st_w_valid_s  && !axi_resp_s.w_ready),
                           (axi_resp_s.r_valid && !rd_r_ready_s),
                           (rd_ar_valid_s && !axi_resp_s.ar_ready)};
  for (genvar gp = 0; gp < 4; gp++) begin : gen_pmu_ph_cnt
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ph
      if (!rst_ni)                pmu_phase_q[gp] <= '0;
      else if (pmu_clr_ev)        pmu_phase_q[gp] <= '0;
      else if (pmu_ph_inc[gp])    pmu_phase_q[gp] <= pmu_phase_q[gp] + 32'd1;
    end
  end
  for (genvar gs = 0; gs < 3; gs++) begin : gen_pmu_st_cnt
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_st
      if (!rst_ni)                pmu_stall_q[gs] <= '0;
      else if (pmu_clr_ev)        pmu_stall_q[gs] <= '0;
      else if (pmu_st_inc[gs])    pmu_stall_q[gs] <= pmu_stall_q[gs] + 32'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // F1 format scaling. TWO cursor conventions, deliberately:
  //
  //   * the LOAD states (ST_LA/ST_LB) count t in **BYTES** along the row;
  //   * ST_MAC counts t in **ELEMENTS**, because only elements bound against k
  //     and only elements decide nibble validity on an odd-k tail.
  //
  // `t_q` is reset at every state transition, so the two meanings never overlap
  // -- the same reuse `i_q`/`j_q` already rely on. Making the load count bytes
  // is what makes the ENTIRE load path format-agnostic: the tile stores bytes
  // keyed by byte position (bank = byte % PeLanes, addr = row*KPerBank +
  // byte/PeLanes), which is exactly what the MAC reads back. So a format only
  // has to say how many bytes a row of k elements occupies, and neither loader
  // needs a per-format branch. FP8 reuses this unchanged; BF16/FP16/FP32 will
  // need only their MAC-side gather, not a new loader.
  function automatic logic [31:0] fmt_row_bytes(
      input logic [31:0] elems
  );
    // INT4 packs two elements per byte; ceil so an odd count keeps its last
    // element. FP8/INT8 are one byte. FP16/BF16 are two bytes. FP32 is four.
    return g6lc_ai_island_cfg_pkg::ai_row_bytes(numfmt_q, elems);
  endfunction

  function automatic logic [31:0] fmt_ld_to_stride(
      input logic [15:0] ld
  );
    return fmt_row_bytes(32'(ld));
  endfunction

  // `t` is a BYTE offset within the row (load-state convention above), so no
  // conversion happens here -- the caller already scaled it.
  function automatic logic [AddrWidth-1:0] a_addr(
      input logic [AddrWidth-1:0] base,
      input logic [31:0] i, t,
      input logic [15:0] lda
  );
    return base + AddrWidth'((i * fmt_ld_to_stride(lda) + t));
  endfunction

  // AI-X9: B is k-major. `ldb` strides j; elements run contiguously along t,
  // exactly like A. So this is a_addr with the row index swapped, which is what
  // lets one traversal and one format-scaling rule serve both operands, and what
  // makes sub-byte packing expressible (two INT4 elements in a byte are
  // consecutive t and therefore feed the same C[i,j]).
  function automatic logic [AddrWidth-1:0] b_addr(
      input logic [AddrWidth-1:0] base,
      input logic [31:0] t, j,
      input logic [15:0] ldb
  );
    return base + AddrWidth'((j * fmt_ld_to_stride(ldb) + t));
  endfunction

  function automatic logic [AddrWidth-1:0] c_addr(
      input logic [AddrWidth-1:0] base,
      input logic [31:0] i, j, n
  );
    return base + AddrWidth'(((i * n + j) << 2));
  endfunction

  function automatic logic signed [7:0] byte_from_beat(
      input logic [DataWidth-1:0] data,
      input logic [BeatLaneW-1:0] lane
  );
    return data[8*lane +: 8];
  endfunction

  // Align AR address to beat boundary
  function automatic logic [AddrWidth-1:0] beat_align(input logic [AddrWidth-1:0] a);
    return {a[AddrWidth-1:BeatAlignW], BeatAlignW'(0)};
  endfunction

  // Beats needed to transfer `rem` elements starting at byte offset `lane0`
  // (row-contiguous). Caps at MaxBurstBeats. Assumes PeLanes >= BytesPerBeat
  // so each full beat is absorbed in one cycle for A; B oct-drain does the same
  // at DataWidth=64 (up to 8 B/cycle).
  function automatic logic [7:0] beats_for_rem(
      input logic [31:0] rem,
      input logic [BeatLaneW-1:0] lane0
  );
    // Elements absorbed per beat is min(BytesPerBeat, PeLanes), both powers of
    // two, so the ceiling division is a constant shift (no divider cell).
    return 8'(g6lc_ai_island_cfg_pkg::ai_beats_for_rem(rem, 32'(lane0), BytesPerBeat,
                                                       ElemsPerBeatShift, MaxBurstBeats));
  endfunction

  // N=1: identity (return nb). N>1: do not cross DramChanShift stripe.
  function automatic logic [7:0] cap_beats_to_stripe(
      input logic [AddrWidth-1:0] addr,
      input logic [7:0] nb
  );
    automatic int unsigned maxb;
    maxb = g6lc_ai_island_cfg_pkg::dram_beats_in_stripe(
        NrChannels, ChanShift, BytesPerBeat, 64'(addr));
    if (32'(nb) > maxb) return maxb[7:0];
    return nb;
  endfunction

  function automatic logic [31:0] cap_nbeats_to_stripe(
      input logic [AddrWidth-1:0] addr,
      input logic [31:0] nbeats
  );
    automatic int unsigned maxb;
    maxb = g6lc_ai_island_cfg_pkg::dram_beats_in_stripe(
        NrChannels, ChanShift, BytesPerBeat, 64'(addr));
    if (nbeats > maxb) return 32'(maxb);
    return nbeats;
  endfunction

  // C beats are 8 bytes (aw.size=3), not the A/B beat. At DataWidth=64 the
  // two widths match, so the stripe cap is the same number as cap_nbeats.
  function automatic logic [31:0] cap_c_nbeats(
      input logic [AddrWidth-1:0] addr,
      input logic [31:0] nbeats
  );
    automatic int unsigned maxb;
    maxb = g6lc_ai_island_cfg_pkg::dram_beats_in_stripe(
        NrChannels, ChanShift, 8, 64'(addr));
    if (nbeats > maxb) return 32'(maxb);
    return nbeats;
  endfunction

  typedef struct packed {
    logic [DataWidth-1:0]   data;
    logic [DataWidth/8-1:0] strb;
  } wbeat_t;

  // Put `nbytes` (4 or 8) of `payload` on the byte lane `addr` selects.
  // DataWidth=64 and an 8-byte-aligned pair lands in [63:0] with strobe 8'hFF.
  // Bytes past the beat edge drop; the loop form is kept as wbeat_at_ref.
  function automatic wbeat_t wbeat_at_ref(
      input logic [63:0] payload,
      input int unsigned nbytes,
      input logic [31:0] addr
  );
    automatic wbeat_t b;
    automatic int unsigned lane, i, at;
    b.data = '0;
    b.strb = '0;
    lane = unsigned'(addr) & (BytesPerBeat - 1);
    for (i = 0; i < 8; i++) begin
      at = lane + i;
      if (i < nbytes && at < BytesPerBeat) begin
        b.data[8*at +: 8] = payload[8*i +: 8];
        b.strb[at]        = 1'b1;
      end
    end
    return b;
  endfunction

  function automatic wbeat_t wbeat_at(
      input logic [63:0] payload,
      input int unsigned nbytes,
      input logic [31:0] addr
  );
    // Barrel-shift form (D4): clamp the byte count to what fits past the
    // lane, mask the payload, one shift for data and one for the strobe.
    // `nfit` = bytes of payload surviving the beat edge (drops partial
    // byte lane, matching the reference loop's `at < BytesPerBeat`).
    automatic wbeat_t b;
    automatic int unsigned nfit;
    nfit  = (nbytes > BytesPerBeat - (unsigned'(addr) & (BytesPerBeat - 1)))
          ? BytesPerBeat - (unsigned'(addr) & (BytesPerBeat - 1)) : nbytes;
`ifdef G6LC_MUT_AI_WBEAT_LANE0
    // Review mutant: lane forced to 0 � misaligned beats fail.
    b.data = ((nfit >= 8) ? payload
             : payload & ((64'd1 << (8 * nfit)) - 64'd1));
    b.strb = BytesPerBeat'((8'd1 << nfit) - 8'd1);
`else
    b.data = ((nfit >= 8) ? payload
             : payload & ((64'd1 << (8 * nfit)) - 64'd1))
             << (8 * (unsigned'(addr) & (BytesPerBeat - 1)));
    b.strb = BytesPerBeat'(((8'd1 << nfit) - 8'd1))
             << (unsigned'(addr) & (BytesPerBeat - 1));
`endif
    return b;
  endfunction

  // One C beat: the `nwords` (a power of two, 2 or StoreWordsMax) consecutive
  // 32-bit words placed at the byte lane the address selects (0 when aligned).
  function automatic wbeat_t wbeat_words_ref(
      input logic [31:0] addr,
      input int unsigned nwords
  );
    automatic wbeat_t bt;
    automatic int unsigned lane, w, at;
    bt.data = '0;
    bt.strb = '0;
    lane = unsigned'(addr) & (BytesPerBeat - 1);
    for (w = 0; w < StoreWordsMax; w++) begin
      at = lane + 4 * w;
      if (w < nwords && at + 3 < BytesPerBeat) begin
        bt.data[8*at +: 32] = c_rx_data[w];
        bt.strb[at +: 4]    = 4'hF;
      end
    end
    return bt;
  endfunction

  function automatic wbeat_t wbeat_words(
      input logic [31:0] addr,
      input int unsigned nwords
  );
    // Barrel-shift form (D4): pack c_rx_data, clamp to words that fit a
    // beat (a word lands only when all 4 bytes do: at+3 < BytesPerBeat),
    // one shift for data and strobe.
    automatic wbeat_t bt;
    automatic int unsigned wfit;
    automatic logic [StoreWordsMax*32-1:0] pw;
    for (int unsigned w = 0; w < StoreWordsMax; w++)
      pw[32*w +: 32] = c_rx_data[w];
    wfit = (nwords > (BytesPerBeat - (unsigned'(addr) & (BytesPerBeat - 1))) / 4)
         ? (BytesPerBeat - (unsigned'(addr) & (BytesPerBeat - 1))) / 4 : nwords;
    bt.data = (DataWidth'(pw) & ((DataWidth'(1) << (32 * wfit)) - 1))
              << (8 * (unsigned'(addr) & (BytesPerBeat - 1)));
    bt.strb = BytesPerBeat'(((8'd1 << (4 * wfit)) - 8'd1))
              << (unsigned'(addr) & (BytesPerBeat - 1));
    return bt;
  endfunction

  // Elements covered by `nb` beats starting at byte lane `lane0`, cap `rem`
  function automatic logic [31:0] elems_for_burst(
      input logic [31:0] rem,
      input logic [BeatLaneW-1:0] lane0,
      input logic [7:0] nb
  );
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

  // Bank map: bank = t % PeLanes (or t for A / B along reduction);
  // local index = i * KPerBank + t / PeLanes  (A); for B: j * KPerBank + t / PeLanes
  // PeLanes is a power of two (asserted): bank select is a mask, row index a shift,
  // so no $div/$mod cell survives synthesis on the bank address paths.
  function automatic logic [LaneW-1:0] t_bank(input logic [31:0] t);
    return LaneW'(t & 32'(PeLanes - 1));
  endfunction

  // Flat panel: row i of A (row j of B) starts at i << pitch_sh_q bank words;
  // `t` is the byte offset in the row, PeLanes bytes per word.
  function automatic logic [OperandBankAddrW-1:0] a_bank_addr(
      input logic [31:0] i, t
  );
    return OperandBankAddrW'(g6lc_ai_island_cfg_pkg::ai_flat_row_word(i, pitch_sh_q, t, LaneShift));
  endfunction

  // Column group of B row j and its row index inside the group.
  function automatic logic [ColW-1:0] col_grp(input logic [31:0] j);
    return ColW'(j & 32'(OutCols - 1));
  endfunction
  function automatic logic [OperandBankAddrW-1:0] b_bank_addr(
      input logic [31:0] t, j
  );
    return OperandBankAddrW'(g6lc_ai_island_cfg_pkg::ai_flat_row_word(j >> ColShift, pitch_sh_q, t, LaneShift)) + b_base_q;
  endfunction

  // C bank map: bank = j % PeLanes; local = i * KPerBank + j / PeLanes
  function automatic logic [LaneW-1:0] c_bank(input logic [31:0] j);
    return LaneW'(j & 32'(PeLanes - 1));
  endfunction

  // pragma translate_off
  initial assert (KPerBank == 0 || (KPerBank & (KPerBank - 1)) == 0)
    else $fatal(1, "g6lc_ai_gemm_seq: KPerBank %0d not power-of-two", KPerBank);
  // pragma translate_on
  function automatic logic [BankAddrW-1:0] c_bank_addr(
      input logic [31:0] i, j
  );
    // D2b: KPerBank is asserted power-of-two (LimN and PeLanes are powers
    // of two in every shipped cfg); the row*KPerBank is then a shift.
    return BankAddrW'((int'(i) << $clog2(KPerBank)) + int'(j >> LaneShift));
  endfunction

  logic [AddrWidth-1:0] a_cur, b_cur, a_ar_cur, b_ar_cur, c_store_addr;
  // The trail store may run: the cursor row is complete, or (even n) it is the
  // row under computation and at least one whole pair beyond the cursor is written.
  // A burst inside the row waits for TrailMinPairs written pairs, and rows shorter
  // than TrailMinCols are stored only once complete: on a 16-column row the split
  // into two AWs cost 2-5 cycles on the 8-lane bench, while a 512-column decode row
  // hides its whole ~n/2-beat store tail behind the MAC (778 -> ~530 cycles).
  localparam int unsigned TrailMinPairs = 4;
  localparam int unsigned TrailMinCols  = 32;
  logic trail_ready;
  assign trail_ready = stc_i_q < 32'(c_rows_done_q) ||
                       (!n_q[0] && n_q >= 32'(TrailMinCols) &&
                        32'(c_cols_row_q) == stc_i_q &&
                        c_cols_done_q >= stc_j_q + 32'(2 * TrailMinPairs));
  // Receive cursors (tile write / MAC)
  // D2a registered cursors: a_cur_q/b_cur_q carry the receive element
  // address; a_addr/b_addr stay as translate_off miters below. The row
  // bases and per-job strides are job-constant registers latched at start.
  logic [AddrWidth-1:0] a_cur_q, b_cur_q;
  logic [AddrWidth-1:0] a_row_base_q, b_row_base_q;
  logic [31:0]          stride_a_q, stride_b_q, stride_b_grp_q;
  assign a_cur        = a_cur_q;
  assign b_cur        = b_cur_q;
  // r21: the issue cursors advance one row at a time, so their row offsets
  // are maintained incrementally in the function's 32-bit domain instead of
  // multiplying the row index on the AR planner's capture path.
  // Byte-sliced `ar_a_off_q` & `ar_b_off_q` + 16-bit carry-select (<13.5 FO4 vs 24.80 at L2442!)
  logic [31:0] ar_a_off_q, ar_b_off_q;
  wire         ar_id_z = (ar_i_d[15:0] == 16'd0) && (ar_i_d[31:16] == 16'd0);
  wire         ar_jd_z = (ar_j_d[15:0] == 16'd0) && (ar_j_d[31:16] == 16'd0);
  wire [31:0]  ar_a_step_w = ar_a_off_q + stride_a_q;
  wire [31:0]  ar_b_step_w = ar_b_off_q + stride_b_q;
  for (genvar b = 0; b < 4; b++) begin : gen_ar_ab_off_b
    logic ie_b, je_b, iz_b, jz_b;
    assign ie_b = ar_i_en;
    assign je_b = ar_j_en;
    assign iz_b = ar_id_z;
    assign jz_b = ar_jd_z;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_aoff_b
      if (!rst_ni)   ar_a_off_q[b*8 +: 8] <= '0;
      else if (ie_b) ar_a_off_q[b*8 +: 8] <= iz_b ? 8'd0 : ar_a_step_w[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_boff_b
      if (!rst_ni)   ar_b_off_q[b*8 +: 8] <= '0;
      else if (je_b) ar_b_off_q[b*8 +: 8] <= jz_b ? 8'd0 : ar_b_step_w[b*8 +: 8];
    end
  end
  assign a_ar_cur     = pa_q + AddrWidth'(ar_a_off_q + ar_t_q);
  assign b_ar_cur     = pb_q + AddrWidth'(ar_b_off_q + ar_t_q);
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      load_active |-> a_ar_cur == a_addr(pa_q, ar_i_q, ar_t_q, lda_q) &&
                      b_ar_cur == b_addr(pb_q, ar_t_q, ar_j_q, ldb_q));
  // pragma translate_on
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
  assign c_store_addr = c_addr(pc_q, stc_i_q, stc_j_q, ldc_eff);
`endif
  logic store_plan_valid;
  // Issue cursors (AR address may run ahead of receive)
  // Store address uses trail cursor (not MAC i/j)
  assign ar_head_lane = ar_lane_mem_q[0];

  // r21: one operand word address per cycle. The row byte base advances in
  // whole lane groups (mac_step elements = PeLanes bytes, or 2*PeLanes INT4
  // elements), so every lane of a bank word shares the row word, and the
  // valid output columns of a group share the B row. Per-lane validity is
  // the same fact the operand publication uses.
  logic [31:0] rd_byte_base;
  logic [OperandBankAddrW-1:0] a_rd_addr_c, b_rd_addr_c;
  logic lane_live [PeLanes];
  logic operand_active;
  // Genvar per-lane SRAM read routing + 8-lane buffered `a_rd_addr_g` / `b_rd_addr_g`
  // (eliminates 256-load unbuffered fanout & 512-LHS `always_comb` bundle at L2485 -> <=11 FO4!)
  assign rd_byte_base = (numfmt_q == 3'd1) ? (t_q >> 1) : (t_q << ai_fmt_shift());
  assign a_rd_addr_c  = a_bank_addr(i_q, rd_byte_base);
  assign b_rd_addr_c  = b_bank_addr(rd_byte_base, j_issue);

  localparam int unsigned RD_FAN_G = (PeLanes + 7) / 8;
  logic [OperandBankAddrW-1:0] a_rda_g [RD_FAN_G], b_rda_g [RD_FAN_G];
  logic [OutCols-1:0]          b_col_en_g [RD_FAN_G];
  logic [OutCols-1:0]          b_col_en_base;
  for (genvar gg = 0; gg < OutCols; gg++) begin : gen_bcen_base
    assign b_col_en_base[gg] = acc_mode_q ? (col_v[0] && (grp_of[0] == ColW'(gg))) : col_v[gg];
  end
  for (genvar rg = 0; rg < RD_FAN_G; rg++) begin : gen_rda_fan
    assign a_rda_g[rg]    = a_rd_addr_c;
    assign b_rda_g[rg]    = b_rd_addr_c;
    assign b_col_en_g[rg] = b_col_en_base;
  end
  for (genvar p = 0; p < PeLanes; p++) begin : gen_ab_rd_p
    localparam int RG = p / 8;
    assign a_r_req[p]  = lane_live[p];
    assign a_r_addr[p] = a_rda_g[RG];
    for (genvar gg = 0; gg < OutCols; gg++) begin : gen_gg
      assign b_r_req[gg][p]  = lane_live[p] && b_col_en_g[RG][gg];
      assign b_r_addr[gg][p] = b_rda_g[RG];
    end
  end
  // pragma translate_off
  always @(posedge clk_i) if (rst_ni && operand_active) begin
    assert (rd_byte_base[LaneShift-1:0] == '0 || PeLanes == 1)
      else $error("operand byte base is not lane aligned");
    for (int unsigned p = 0; p < PeLanes; p++)
      assert (!lane_live[p] || a_rd_addr_c == a_bank_addr(i_q, rd_byte_base + 32'(p)))
        else $error("lane %0d reads a different operand word", p);
    for (int unsigned g = 0; g < OutCols; g++)
      assert (!col_v[g] || b_rd_addr_c == b_bank_addr(rd_byte_base, j_issue + 32'(g)))
        else $error("column %0d reads a different B word", g);
  end
  // pragma translate_on

  // r21: the store-side read coordinates are functions of registers only
  // (store cursor, running column, pair hold), prepared beside the request
  // decision rather than inside it.
  logic [LaneW-1:0]     rd_bank_c [StoreWordsMax];
  logic [BankAddrW-1:0] rd_addr_c [StoreWordsMax];
  logic [LaneW-1:0]     rd_single_bank_c, rd_hold_bank_c, seed_bank_c;
  logic [BankAddrW-1:0] rd_single_addr_c, rd_hold_addr_c, seed_addr_c;
  for (genvar w = 0; w < StoreWordsMax; w++) begin : gen_rd_coords
    assign rd_bank_c[w] = c_bank(w_column_q + 32'(w));
    assign rd_addr_c[w] = c_bank_addr(stc_i_q, w_column_q + 32'(w));
  end
  assign rd_single_bank_c = c_bank(stc_j_q);
  assign rd_single_addr_c = c_bank_addr(stc_i_q, stc_j_q);
  assign rd_hold_bank_c = c_bank(w_column_q + 32'(c_pair_hold_q));
  assign rd_hold_addr_c = c_bank_addr(stc_i_q, w_column_q + 32'(c_pair_hold_q));
  assign seed_bank_c = c_bank(seed_j);
  assign seed_addr_c = c_bank_addr(seed_i, seed_j);
  always_comb begin
    logic trail, pair_store;
    logic [31:0] beats_done, column;
    pair_store = DataWidth >= 64 && !n_q[0];
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
    trail = state_q == ST_MAC && DualCRead && DataWidth >= 64 && dot_pending_q == '0 &&
        !acc_mode_q && trail_ready;
`else
    // Once planned, the immutable committed columns belong to the store
    // transaction until B, even if the MAC begins another pipelined dot.
    trail = state_q == ST_MAC && store_plan_valid && !acc_mode_q;
`endif
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
    beats_done = 32'(stc_elem_q >> wsh_q) - 32'(stc_w_left_q);
    column = stc_j_q + (beats_done << wsh_q);
`else
    beats_done = 32'(w_fetch_q);
    column = w_column_q;
`endif
    c_r0_req = 1'b0;
    c_r0_bank = '0;
    c_r0_addr = '0;
    c_r1_req = 1'b0;
    c_r1_bank = '0;
    c_r1_addr = '0;
    for (int unsigned w = 0; w < StoreWordsMax; w++) begin
      c_rx_req[w]  = 1'b0;
      c_rx_bank[w] = '0;
      c_rx_addr[w] = '0;
    end
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
    if (seed_capture) begin
      // Capture alongside the first partial; the accumulator consumes it next cycle.
      c_r0_req  = 1'b1;
      c_r0_bank = c_bank(seed_j);
      c_r0_addr = c_bank_addr(seed_i, seed_j);
    end else if (trail || state_q == ST_STC) begin
      if (!pair_store) begin
        c_r0_req = 1'b1;
        c_r0_bank = c_bank(stc_j_q);
        c_r0_addr = c_bank_addr(stc_i_q, stc_j_q);
      end else if (aw_sent_q && stc_w_left_q != 0) begin
        c_r0_req = 1'b1;
        if (DualCRead) begin
          c_r0_bank = c_bank(column);
          c_r0_addr = c_bank_addr(stc_i_q, column);
          c_r1_req = 1'b1;
          c_r1_bank = c_bank(column + 32'd1);
          c_r1_addr = c_bank_addr(stc_i_q, column + 32'd1);
          // Wide beat: columns 2..W-1 of the beat as well.
          if (wide_c_q)
            for (int unsigned w = 2; w < StoreWordsMax; w++) begin
              c_rx_req[w]  = 1'b1;
              c_rx_bank[w] = c_bank(column + 32'(w));
              c_rx_addr[w] = c_bank_addr(stc_i_q, column + 32'(w));
            end
        end else begin
          c_r0_bank = c_bank(column + 32'(c_pair_hold_q));
          c_r0_addr = c_bank_addr(stc_i_q, column + 32'(c_pair_hold_q));
        end
      end
    end
`else
  end
  // Independent per-port `assign`s + `sp_q0` companion (eliminates 300-bit `always_comb` bundle at L2622!)
  logic rd_sel_seed, rd_sel_store, rd_sel_single, rd_sel_pair;
  assign rd_sel_seed   = seed_capture;
  assign rd_sel_store  = w_fetch_needed && ((state_m0_q == ST_STC) || ((state_m0_q == ST_MAC) && !acc_m0_q));
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni) $onehot0({rd_sel_seed, rd_sel_store}));
  // pragma translate_on
  assign rd_sel_single = rd_sel_store && !sp_q0;
  assign rd_sel_pair   = rd_sel_store &&  sp_q0 && aw_sent_q && (stc_w_left_q != '0);

  wire c_r0_use_seed = (state_m0_q == ST_MAC) && acc_m0_q;
  assign c_r0_req  = rd_sel_seed || rd_sel_single || rd_sel_pair;
  wire [LaneW-1:0] pair_bk = DualCRead ? rd_bank_c[0] : rd_hold_bank_c;
  assign c_r0_store_bank   = sp_q0 ? pair_bk : rd_single_bank_c;
  assign c_r0_bank = ({LaneW{c_r0_use_seed}}                  & seed_bank_c)   |
                     ({LaneW{!c_r0_use_seed &&  sp_q0}}       & pair_bk)       |
                     ({LaneW{!c_r0_use_seed && !sp_q0}}       & rd_single_bank_c);
  for (genvar ab = 0; ab < (BankAddrW + 7) / 8; ab++) begin : gen_cr0_ad_b
    localparam int LO = ab * 8;
    localparam int HI = ((LO + 7) < BankAddrW) ? (LO + 7) : (BankAddrW - 1);
    logic us_b, sp_b;
    assign us_b = c_r0_use_seed;
    assign sp_b = !c_r0_use_seed && sp_q0;
    wire [HI-LO:0] pair_ad = DualCRead ? rd_addr_c[0][HI:LO] : rd_hold_addr_c[HI:LO];
    assign c_r0_addr[HI:LO] = ({(HI-LO+1){us_b}} & seed_addr_c[HI:LO]) |
                              ({(HI-LO+1){sp_b}} & pair_ad)            |
                              ({(HI-LO+1){!us_b && !sp_b}} & rd_single_addr_c[HI:LO]);
  end
  assign c_r1_req  = DualCRead && rd_sel_pair;
  assign c_r1_bank = rd_bank_c[1];
  assign c_r1_addr = rd_addr_c[1];
  assign c_rx_req[0]  = 1'b0;
  assign c_rx_bank[0] = '0;
  assign c_rx_addr[0] = '0;
  if (StoreWordsMax > 1) begin : gen_crx1_zero
    assign c_rx_req[1]  = 1'b0;
    assign c_rx_bank[1] = '0;
    assign c_rx_addr[1] = '0;
  end
  for (genvar gw = 2; gw < StoreWordsMax; gw++) begin : gen_crx_w
    assign c_rx_req[gw]  = DualCRead && rd_sel_pair && wide_c_q;
    assign c_rx_bank[gw] = rd_bank_c[gw];
    assign c_rx_addr[gw] = rd_addr_c[gw];
  end
`endif

  // Operand publication has no state: values and masks still enter the PE
  // together. Format layouts are fixed wiring, not a runtime shifted index.
  logic pack_byte, pack_half, pack_word;
  logic [31:0] operand_byte_base, pk_byte_base;
  logic [7:0] operand_b [OutCols][PeLanes];
  logic [ColW-1:0] grp_of_rd [OutCols];
  logic col_v_rd [OutCols];
  assign operand_active = (state_m2_q == ST_MAC) && rows_left_q;
  assign pk_byte_base = rd_t_q << ai_fmt_shift();
  for (genvar gg = 0; gg < OutCols; gg++) begin : gen_grp_col_rd
    assign grp_of_rd[gg] = col_grp(rd_j_q + 32'(gg));
    assign col_v_rd[gg]  = ((gg == 0) || !acc_m0_q) && (rd_j_q < n_minus_grd_q[gg]);
  end
  assign pack_byte = ai_fmt_bytes() == 32'd1;
  assign pack_half = ai_fmt_bytes() == 32'd2;
  assign pack_word = ai_fmt_bytes() == 32'd4;
  assign operand_byte_base = t_q << ai_fmt_shift();
  // 2-level `8 x (PeLanes/8)` fanout tree on `acc_m1_q` & `grp_of_rd[g]` inside `gen_operand_group`
  // (breaks 256-load `acc_mode_q` broadcast across `OutCols x PeLanes` -> kills L2726/L2683/L3848!)
  localparam int unsigned OPB_GRP = (PeLanes + 7) / 8;
  for (genvar g = 0; g < OutCols; g++) begin : gen_operand_group
    logic [OPB_GRP-1:0] am_bg;
    logic [ColW-1:0]    gr_bg [OPB_GRP];
    for (genvar pg = 0; pg < OPB_GRP; pg++) begin : gen_opb_fan
      assign am_bg[pg] = acc_m1_q;
      assign gr_bg[pg] = grp_of_rd[g];
    end
    for (genvar p = 0; p < PeLanes; p++) begin : gen_byte
      localparam int PG = p / 8;
      // Genvar one-hot mux across `OutCols` instead of dynamic `b_r_data[grp][p]`
      logic [7:0] br_acc_p;
      for (genvar bi = 0; bi < 8; bi++) begin : gen_bi
        logic [OutCols-1:0] bcol;
        for (genvar cg = 0; cg < OutCols; cg++) begin : gen_cg
          assign bcol[cg] = (gr_bg[PG] == ColW'(cg)) & b_r_data[cg][p][bi];
        end
        assign br_acc_p[bi] = |bcol;
      end
      assign operand_b[g][p] = am_bg[PG] ? br_acc_p : b_r_data[g][p];
    end
  end
  // 2-level `8 x (PeLanes/8)` fanout tree on `rd_v_q` & `operand_active` & `pack_*`
  // (breaks 64-load broadcast across `PeLanes` at L2629 -> <=15 FO4!)
  localparam int unsigned N_PL_GRP = (PeLanes + 7) / 8;
  logic [N_PL_GRP-1:0] rdv_pl_g, opa_pl_g, pb_pl_g, ph_pl_g, pw_pl_g, nf1_pl_g;
  for (genvar pg = 0; pg < N_PL_GRP; pg++) begin : gen_pl_fan
    assign rdv_pl_g[pg] = rd_v_q;
    assign opa_pl_g[pg] = operand_active;
    assign pb_pl_g[pg]  = pack_byte;
    assign ph_pl_g[pg]  = pack_half;
    assign pw_pl_g[pg]  = pack_word;
    assign nf1_pl_g[pg] = (numfmt_q == 3'd1);
  end

  for (genvar p = 0; p < PeLanes; p++) begin : gen_operand_lane
    localparam int PG = p / 8;
    logic nibble0_live, nibble1_live, byte_live, float_live;
    logic [31:0] half_a, word_a;
    assign nibble0_live = rdv_pl_g[PG] && ((rd_t_q + 32'(2*p)) < k_q);
    assign nibble1_live = rdv_pl_g[PG] && ((rd_t_q + 32'(2*p+1)) < k_q);
    assign byte_live    = rdv_pl_g[PG] && ((pk_byte_base + 32'(p)) < k_bytes);
    assign float_live   = rdv_pl_g[PG] && !nf1_pl_g[PG] &&
                          (32'(p) < mac_step) && ((rd_t_q + 32'(p)) < k_q);
    assign pe_v[p]      = nf1_pl_g[PG] ? nibble0_live : float_live;
    assign lane_live[p] = nf1_pl_g[PG] ? (opa_pl_g[PG] && ((t_q + 32'(2*p)) < k_q))
                                       : (opa_pl_g[PG] && ((operand_byte_base + 32'(p)) < k_bytes));
    assign pe_a[p] = nf1_pl_g[PG] ?
        (nibble0_live ? {nibble1_live ? a_r_data[p][7:4] : 4'd0, a_r_data[p][3:0]} : 8'd0) :
        (byte_live ? a_r_data[p] : 8'd0);
    if (2*p+1 < PeLanes) begin : gen_half
      assign half_a = {16'd0, a_r_data[2*p+1], a_r_data[2*p]};
    end else assign half_a = '0;
    if (4*p+3 < PeLanes) begin : gen_word
      assign word_a = {a_r_data[4*p+3], a_r_data[4*p+2], a_r_data[4*p+1], a_r_data[4*p]};
    end else assign word_a = '0;
    for (genvar fb = 0; fb < 4; fb++) begin : gen_paf_b
      logic fl_b, pb_b, ph_b, pw_b;
      assign fl_b = float_live;
      assign pb_b = pb_pl_g[PG];
      assign ph_b = ph_pl_g[PG];
      assign pw_b = pw_pl_g[PG];
      wire [7:0] ab_b = (fb == 0) ? a_r_data[p] : 8'd0;
      assign pe_a_float[p][fb*8 +: 8] = fl_b ?
          (({8{pb_b}} & ab_b) | ({8{ph_b}} & half_a[fb*8 +: 8]) | ({8{pw_b}} & word_a[fb*8 +: 8])) : 8'd0;
    end
    for (genvar g = 0; g < OutCols; g++) begin : gen_column
      logic [31:0] half_b, word_b;
      assign pe_b[g][p] = nf1_pl_g[PG] ?
          (nibble0_live ? {nibble1_live ? operand_b[g][p][7:4] : 4'd0, operand_b[g][p][3:0]} : 8'd0) :
          (byte_live ? operand_b[g][p] : 8'd0);
      if (2*p+1 < PeLanes) begin : gen_half
        assign half_b = {16'd0, operand_b[g][2*p+1], operand_b[g][2*p]};
      end else assign half_b = '0;
      if (4*p+3 < PeLanes) begin : gen_word
        assign word_b = {operand_b[g][4*p+3], operand_b[g][4*p+2],
                         operand_b[g][4*p+1], operand_b[g][4*p]};
      end else assign word_b = '0;
      for (genvar fb = 0; fb < 4; fb++) begin : gen_pbf_b
        logic fl_b, pb_b, ph_b, pw_b;
        assign fl_b = float_live;
        assign pb_b = pb_pl_g[PG];
        assign ph_b = ph_pl_g[PG];
        assign pw_b = pw_pl_g[PG];
        wire [7:0] bb_b = (fb == 0) ? operand_b[g][p] : 8'd0;
        assign pe_b_float[g][p][fb*8 +: 8] = fl_b ?
            (({8{pb_b}} & bb_b) | ({8{ph_b}} & half_b[fb*8 +: 8]) | ({8{pw_b}} & word_b[fb*8 +: 8])) : 8'd0;
      end
    end
  end
  // pragma translate_off
  always @(posedge clk_i) if (rst_ni && operand_active && !acc_mode_q)
    assert ((j_issue & 32'(OutCols-1)) == 0)
      else $error("normal MAC column group is not aligned");
`ifdef G6LC_AI_HYP_R20_CHECK
  int unsigned r20_operand_checks;
  logic [7:0] r20_formats;
  // Independent dynamic-index reference, sampled after the issue edge settles.
  always @(negedge clk_i) begin : check_r20_operands
    logic [31:0] base, e0, e1, off, af, bf;
    logic [7:0] ai, bi;
    logic v;
    if (!rst_ni) begin
      r20_operand_checks = 0;
      r20_formats = '0;
    end else begin
      base = numfmt_q == 3'd1 ? rd_t_q >> 1 : rd_t_q << ai_fmt_shift();
      for (int p = 0; p < PeLanes; p++) begin
        ai = '0; af = '0; v = 1'b0;
        e0 = rd_t_q + 32'(2*p); e1 = e0 + 32'd1;
        off = 32'(p) << ai_fmt_shift();
        if (rd_v_q) begin
          if (numfmt_q == 3'd1) begin
            v = e0 < k_q;
            if (v) ai = {e1 < k_q ? a_r_data[p][7:4] : 4'd0, a_r_data[p][3:0]};
          end else begin
            if (base + 32'(p) < k_bytes) ai = a_r_data[p];
            v = 32'(p) < mac_step && rd_t_q + 32'(p) < k_q;
            if (v) case (ai_fmt_bytes())
              1: af = {24'd0, a_r_data[off]};
              2: af = {16'd0, a_r_data[off+1], a_r_data[off]};
              4: af = {a_r_data[off+3], a_r_data[off+2], a_r_data[off+1], a_r_data[off]};
              default: ;
            endcase
          end
        end
        assert (pe_v[p] === v && pe_a[p] === ai && pe_a_float[p] === af)
          else $fatal(1, "r20 A/valid packing mismatch lane=%0d fmt=%0d", p, numfmt_q);
        for (int g = 0; g < OutCols; g++) begin
          bi = '0; bf = '0;
          if (rd_v_q) begin
            if (numfmt_q == 3'd1) begin
              if (v) bi = {e1 < k_q ? b_r_data[grp_of_rd[g]][p][7:4] : 4'd0,
                           b_r_data[grp_of_rd[g]][p][3:0]};
            end else begin
              if (base + 32'(p) < k_bytes) bi = b_r_data[grp_of_rd[g]][p];
              if (v) case (ai_fmt_bytes())
                1: bf = {24'd0, b_r_data[grp_of_rd[g]][off]};
                2: bf = {16'd0, b_r_data[grp_of_rd[g]][off+1], b_r_data[grp_of_rd[g]][off]};
                4: bf = {b_r_data[grp_of_rd[g]][off+3], b_r_data[grp_of_rd[g]][off+2],
                         b_r_data[grp_of_rd[g]][off+1], b_r_data[grp_of_rd[g]][off]};
                default: ;
              endcase
            end
          end
          assert (pe_b[g][p] === bi && pe_b_float[g][p] === bf)
            else $fatal(1, "r20 B packing mismatch group=%0d lane=%0d fmt=%0d", g, p, numfmt_q);
        end
      end
      if (rd_v_q) begin
        r20_operand_checks = r20_operand_checks + PeLanes;
        r20_formats = r20_formats | (8'd1 << numfmt_q);
      end
    end
  end
  final $display("[r20] operand_checks=%0d formats=%b", r20_operand_checks, r20_formats);
`endif
  // pragma translate_on

  // D6 hoist: AR/store issue address math moved out of the mega-block.
  // Each *_pre wire is a pure function of registered state + axi_resp_s;
  // the mega-block only selects/consumes them (same expressions, evaluated
  // unconditionally -- functionally identical).
  logic [AddrWidth-1:0] ar_a_pre_addr,  ar_b_pre_addr;
  logic [BeatLaneW-1:0] ar_a_pre_lane,  ar_b_pre_lane;
  logic [31:0]          ar_a_pre_rem,   ar_b_pre_rem;
  logic [7:0]           ar_a_pre_nb,    ar_b_pre_nb;
  logic [31:0]          ar_a_pre_elems, ar_b_pre_elems;
  logic                 ar_a_pre_row_last, ar_b_pre_row_last;
`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
  always_comb begin
    ar_a_pre_lane     = a_ar_cur[BeatAlignW-1:0];
    ar_a_pre_addr     = beat_align(a_ar_cur);
    ar_a_pre_rem      = beats_for_rem(k_bytes - ar_t_q, ar_a_pre_lane);
    ar_a_pre_nb       = cap_beats_to_stripe(ar_a_pre_addr, ar_a_pre_rem);
    ar_a_pre_elems    = elems_for_burst(k_bytes - ar_t_q, ar_a_pre_lane, ar_a_pre_nb);
    ar_a_pre_row_last = (ar_t_q + ar_a_pre_elems) >= k_bytes;
  end
  always_comb begin
    ar_b_pre_lane     = b_ar_cur[BeatAlignW-1:0];
    ar_b_pre_addr     = beat_align(b_ar_cur);
    ar_b_pre_rem      = beats_for_rem(k_bytes - ar_t_q, ar_b_pre_lane);
    ar_b_pre_nb       = cap_beats_to_stripe(ar_b_pre_addr, ar_b_pre_rem);
    ar_b_pre_elems    = elems_for_burst(k_bytes - ar_t_q, ar_b_pre_lane, ar_b_pre_nb);
    ar_b_pre_row_last = (ar_t_q + ar_b_pre_elems) >= k_bytes;
  end
`else
  // The issue cursor remains owned by the sequencer. Plan exactly one burst
  // from that stable cursor, hold all facts together until local AR acceptance,
  // then resample the updated cursor. No speculative cursor or FIFO replay.
  logic [2:0] ar_plan_phase_q;
  logic ar_plan_b_q, ar_plan_valid;
  logic [AddrWidth-1:0] ar_plan_addr_q;
  logic [BeatLaneW-1:0] ar_plan_lane_q;
  logic [31:0] ar_plan_rem_q, ar_plan_capacity_q, ar_plan_elems_q;
  logic [7:0] ar_plan_nb_q;
  logic ar_plan_last_q;
  logic ar_plan_final_row_q, ar_plan_terminal_q;
  // r23: beats left in the DRAM stripe at the planned (beat-aligned) address,
  // as 2^(C-s) - offset/2^s with constant shifts (same identity as the store
  // planner; the planned address is beat aligned so no sticky term exists).
  // Narrow 8-bit complement for `ar_stripe_beats_c` (eliminates 32-bit subtractor + compare at L2861 -> <=11 FO4!)
  logic [31:0] ar_stripe_beats_c;
  if (NrChannels <= 1) begin : gen_ar_stripe_single
    assign ar_stripe_beats_c = 32'd255;
  end else if (ChanShift > BeatAlignW) begin : gen_ar_stripe
    localparam int unsigned AR_SBW = ChanShift - BeatAlignW;
    if (AR_SBW <= 8) begin : gen_ar_sb_narrow
      wire [AR_SBW:0] sb_rem = (AR_SBW+1)'(1 << AR_SBW) - {1'b0, ar_plan_addr_q[BeatAlignW +: AR_SBW]};
      assign ar_stripe_beats_c = (sb_rem > (AR_SBW+1)'(255)) ? 32'd255 : 32'(sb_rem);
    end else begin : gen_ar_sb_wide
      wire sb_hi_ones = &ar_plan_addr_q[ChanShift-1 : BeatAlignW+8];
      wire [8:0] sb_tail = {1'b0, ~ar_plan_addr_q[BeatAlignW +: 8]} + 9'd1;
      assign ar_stripe_beats_c = (!sb_hi_ones || sb_tail[8]) ? 32'd255 : {24'd0, sb_tail[7:0]};
    end
  end else begin : gen_ar_stripe_unit
    assign ar_stripe_beats_c = 32'd1;
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      ar_plan_phase_q == 3'd2 |-> ar_plan_nb_q > 0 &&
      (32'(ar_plan_nb_q) > ar_stripe_beats_c ? ar_stripe_beats_c[7:0] : ar_plan_nb_q) ==
          cap_beats_to_stripe(ar_plan_addr_q, ar_plan_nb_q));
  // pragma translate_on
  assign ar_plan_valid = ar_plan_phase_q == 3'd5 &&
      ((state_q == ST_LA && !ar_plan_b_q) || (state_q == ST_LB && ar_plan_b_q));
  // A146: per-byte replicated select on 64-bit aligned operand AR address
  // (avoids 64-load broadcast on (state_q == ST_LA) inside plan_operand_burst).
  logic [AddrWidth-1:0] ar_plan_addr_a, ar_plan_addr_b, ar_plan_addr_n;
  assign ar_plan_addr_a = beat_align(a_ar_cur);
  assign ar_plan_addr_b = beat_align(b_ar_cur);
  for (genvar bi = 0; bi < (AddrWidth + 7) / 8; bi++) begin : gen_ar_plan_addr
    localparam int unsigned LO = bi * 8;
    localparam int unsigned HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic sel_la_b;
    assign sel_la_b = (state_q == ST_LA);
    assign ar_plan_addr_n[HI:LO] = sel_la_b ? ar_plan_addr_a[HI:LO] : ar_plan_addr_b[HI:LO];
  end
  // H-PT1 + A146: split `plan_operand_burst` into narrow phase/nb FSM vs byte-sliced
  // `ar_plan_addr_q`, `ar_plan_rem_q`, `ar_plan_capacity_q`, `ar_plan_elems_q` (<14 FO4!)
  wire arp_in_load = (state_q == ST_LA) || (state_q == ST_LB);
  wire arp_abort   = !arp_in_load || ((ar_plan_phase_q != 3'd0) && (ar_plan_b_q != (state_q == ST_LB)));
  wire arp_p0      = !arp_abort && (ar_plan_phase_q == 3'd0);
  wire arp_p3      = !arp_abort && (ar_plan_phase_q == 3'd3);
  wire arp_p4      = !arp_abort && (ar_plan_phase_q == 3'd4);
  wire [31:0] arp_rem_w = k_bytes - ar_t_q;
  wire [31:0] arp_cap_w = (32'(ar_plan_nb_q) << BeatAlignW) - 32'(ar_plan_lane_q);
  wire        arp_r_lt_c= (ar_plan_rem_q <  ar_plan_capacity_q);
  wire        arp_r_le_c= (ar_plan_rem_q <= ar_plan_capacity_q);

  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_arp_ad_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic p0_b;
    assign p0_b = arp_p0;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_apa
      if (!rst_ni)   ar_plan_addr_q[HI:LO] <= '0;
      else if (p0_b) ar_plan_addr_q[HI:LO] <= ar_plan_addr_n[HI:LO];
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_arp_w32_b
    logic p0_b, p3_b, p4_b, lt_b;
    assign p0_b = arp_p0;
    assign p3_b = arp_p3;
    assign p4_b = arp_p4;
    assign lt_b = arp_r_lt_c;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_apw
      if (!rst_ni) begin
        ar_plan_rem_q[b*8 +: 8]      <= '0;
        ar_plan_capacity_q[b*8 +: 8] <= '0;
        ar_plan_elems_q[b*8 +: 8]    <= '0;
      end else begin
        if (p0_b) ar_plan_rem_q[b*8 +: 8]      <= arp_rem_w[b*8 +: 8];
        if (p3_b) ar_plan_capacity_q[b*8 +: 8] <= arp_cap_w[b*8 +: 8];
        if (p4_b) ar_plan_elems_q[b*8 +: 8]    <= lt_b ? ar_plan_rem_q[b*8 +: 8] : ar_plan_capacity_q[b*8 +: 8];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : plan_operand_burst
    if (!rst_ni) begin
      ar_plan_phase_q <= '0; ar_plan_b_q <= 1'b0; ar_plan_lane_q <= '0;
      ar_plan_nb_q <= '0; ar_plan_last_q <= 1'b0;
      ar_plan_final_row_q <= 1'b0; ar_plan_terminal_q <= 1'b0;
    end else if (arp_abort) begin
      ar_plan_phase_q <= '0;
    end else begin
      unique case (ar_plan_phase_q)
        3'd0: begin
          ar_plan_b_q         <= (state_q == ST_LB);
          ar_plan_lane_q      <= BeatLaneW'((state_q == ST_LA) ? a_ar_cur : b_ar_cur);
          ar_plan_final_row_q <= (state_q == ST_LA) ? ((ar_i_q + 32'd1) >= m_q) : ((ar_j_q + 32'd1) >= n_q);
          ar_plan_phase_q     <= 3'd1;
        end
        3'd1: begin
          ar_plan_nb_q    <= beats_for_rem(ar_plan_rem_q, ar_plan_lane_q);
          ar_plan_phase_q <= 3'd2;
        end
        3'd2: begin
          ar_plan_nb_q    <= (32'(ar_plan_nb_q) > ar_stripe_beats_c) ? ar_stripe_beats_c[7:0] : ar_plan_nb_q;
          ar_plan_phase_q <= 3'd3;
        end
        3'd3: ar_plan_phase_q <= 3'd4;
        3'd4: begin
          ar_plan_last_q     <= arp_r_le_c;
          ar_plan_terminal_q <= ar_plan_final_row_q && arp_r_le_c;
          ar_plan_phase_q    <= 3'd5;
        end
        3'd5: if (rd_ar_valid_s && axi_resp_s.ar_ready) ar_plan_phase_q <= '0;
        default: ar_plan_phase_q <= '0;
      endcase
    end
  end
  assign ar_a_pre_addr = ar_plan_addr_q;
  assign ar_b_pre_addr = ar_plan_addr_q;
  assign ar_a_pre_lane = ar_plan_lane_q;
  assign ar_b_pre_lane = ar_plan_lane_q;
  assign ar_a_pre_rem = ar_plan_rem_q;
  assign ar_b_pre_rem = ar_plan_rem_q;
  assign ar_a_pre_nb = ar_plan_nb_q;
  assign ar_b_pre_nb = ar_plan_nb_q;
  assign ar_a_pre_elems = ar_plan_elems_q;
  assign ar_b_pre_elems = ar_plan_elems_q;
  assign ar_a_pre_row_last = ar_plan_last_q;
  assign ar_b_pre_row_last = ar_plan_last_q;
`endif

  // Shared with the seed-product launch, including the reference control arm.
  // A38/A39: evaluate independent job-legality checks in parallel and combine
  // with a flat packed OR (removes 17.4-FO4 12-term chained ||).
  logic [5:0] bad_job_terms;
  logic       bad_job;
  assign bad_job_terms[0] = (m_q == 0) || (n_q == 0) || (k_q == 0);
  assign bad_job_terms[1] = (m_q > LimM) || (n_q > LimN) || !cap_ok_c;
  assign bad_job_terms[2] = (ai_fmt_bytes() > MaxElementBytes);
  assign bad_job_terms[3] = (lda_q < k_q[15:0]) || (ldb_q < k_q[15:0]);
  assign bad_job_terms[4] = !g6lc_ai_island_cfg_pkg::ai_elem_aligned(pa_q, numfmt_q) ||
                            !g6lc_ai_island_cfg_pkg::ai_elem_aligned(pb_q, numfmt_q);
  assign bad_job_terms[5] = !g6lc_ai_island_cfg_pkg::ai_c_aligned(pc_q, n_q[0]);
  assign bad_job = |bad_job_terms;

`ifndef G6LC_AI_GEMM_LEGACY_CONTROL
  // r16 hand split. Each next-state/output family has one owner. Cross-family
  // dependencies are transaction events, never partially assigned request structs.
  // The legacy arm is retained only for same-source ablation with the cuts bypassed.
  axi_req_t read_req, store_req;
  logic load_a, load_b, load_active, load_ar_fire, load_r_fire;
  logic load_r_match, load_done, skip_b, seed_done;
  logic [ARSlotW-1:0] issue_slot, receive_slot;
  logic [31:0] receive_row, receive_col, receive_count, receive_rem, receive_room;
  logic [BeatLaneW-1:0] receive_lane;
  logic load_ar_offer, load_r_ready, load_all_issued_q, load_empty_after;
  logic [AddrWidth-1:0] lc_plan_addr;
  logic [7:0] lc_plan_beats;
  logic store_active, store_pair, store_reset, store_b_fire, store_rows_done;
  logic [31:0] store_beats, store_beats_done;
  logic [31:0] store_beat_addr;
  logic [15:0] store_retire_elems;
  logic        rows_left_q;     // r23 registered `i_q < m_q` (declared here: read by store_reset)
  logic [31:0] stc_j_next;      // r127: next store column (see its assign)
  logic        stc_row_done;    // r127: that column closes the row
  wbeat_t store_word;

  // A134 low-fanout 1-bit state mirror for load_active (cuts 8.0-FO4
  // load_a -> load_active chain off load_ar_offer -> load_ar_fire).
  // Replicated `load_active_q` mirrors (`la_act_q0..2`) + `state_m1_q` for `load_a`/`load_b` (<13 FO4!)
  // 6-way replicated `load_active` mirrors (`load_active_q`, `la_act_q1..5`, <=4 loads each!)
  logic load_active_q, la_act_q1, la_act_q2, la_act_q3, la_act_q4, la_act_q5;
  wire  nxt_la_w = (state_d_m01 == ST_LA) || (state_d_m01 == ST_LB);
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_load_active_q
    if (!rst_ni) begin
      load_active_q <= 1'b0; la_act_q1 <= 1'b0; la_act_q2 <= 1'b0;
      la_act_q3     <= 1'b0; la_act_q4 <= 1'b0; la_act_q5 <= 1'b0;
    end else begin
      load_active_q <= nxt_la_w;
      la_act_q1     <= nxt_la_w;
      la_act_q2     <= nxt_la_w;
      la_act_q3     <= nxt_la_w;
      la_act_q4     <= nxt_la_w;
      la_act_q5     <= nxt_la_w;
    end
  end
  assign load_a = (state_m1_q == ST_LA);
  assign load_b = (state_m1_q == ST_LB);
  assign load_active = load_active_q;
  assign load_ar_offer = la_act_q1 && !load_complete_q && !load_all_issued_q &&
                         ar_plan_valid && (ar_hold_q || (ar_inflight_q < ar_max_eff));
  assign load_r_ready  = la_act_q2 && (ar_inflight_q != '0) &&
                         (!SplitArId || !axi_resp_s.r_valid || load_r_match);
  // r21: registered facts and the raw response. In ST_LA every presented R
  // beat belongs to this load, so a final-beat error is visible on the
  // response itself without the acceptance chain.
  assign skip_b = ReuseBEn && reuse_b_skip_q && reuse_b_safe &&
                  !reuse_b_invalidate_i && !err_q &&
                  !(axi_resp_s.r_valid && axi_resp_s.r.resp[1]);
  assign seed_done = lc_e_q >= lc_total_q && !lc_buf_v_q && !lc_ar_busy_q;
  // Slot selection is shared by AR allocation and R matching. A stalled offer
  // keeps its reserved ID even if an older response frees a lower-numbered slot.
  // Genvar 2-level group-first free-slot picker + one-hot `r.id` match
  // (replaces A98 procedural `for (int s = 0; s < MaxAROut; s++)` loop in `select_load_slots`!)
  if (!SplitArId) begin : gen_slot_pick_nosplit
    assign issue_slot   = '0;
    assign receive_slot = '0;
    assign load_r_match = 1'b1;
  end else begin : gen_slot_pick_split
    localparam int unsigned SG_CNT = (MaxAROut + 3) / 4;
    logic [MaxAROut-1:0] sl_free, sl_free_oh, sl_rmatch;
    logic [SG_CNT-1:0]   sg_any_free;
    for (genvar gs = 0; gs < MaxAROut; gs++) begin : gen_sf
      assign sl_free[gs]   = !ar_slot_q[gs].valid;
      assign sl_rmatch[gs] = ar_slot_q[gs].valid && (axi_resp_s.r.id == (ArIdBase + IdWidth'(gs)));
    end
    for (genvar gg = 0; gg < SG_CNT; gg++) begin : gen_sgf
      localparam int G0 = gg * 4;
      wire f0 = sl_free[G0];
      wire f1 = (G0 + 1 < MaxAROut) ? sl_free[G0 + 1] : 1'b0;
      wire f2 = (G0 + 2 < MaxAROut) ? sl_free[G0 + 2] : 1'b0;
      wire f3 = (G0 + 3 < MaxAROut) ? sl_free[G0 + 3] : 1'b0;
      assign sg_any_free[gg] = f0 | f1 | f2 | f3;
      wire gg_en = (gg == 0) ? 1'b1 : ~(|sg_any_free[gg-1:0]);
      assign sl_free_oh[G0] = gg_en & f0;
      if (G0 + 1 < MaxAROut) assign sl_free_oh[G0 + 1] = gg_en & ~f0 & f1;
      if (G0 + 2 < MaxAROut) assign sl_free_oh[G0 + 2] = gg_en & ~f0 & ~f1 & f2;
      if (G0 + 3 < MaxAROut) assign sl_free_oh[G0 + 3] = gg_en & ~f0 & ~f1 & ~f2 & f3;
    end
    logic [ARSlotW-1:0] free_slot_enc, recv_slot_enc;
    for (genvar bi = 0; bi < ARSlotW; bi++) begin : gen_enc_b
      logic [MaxAROut-1:0] fc, rc;
      for (genvar gs = 0; gs < MaxAROut; gs++) begin : gen_gs
        localparam logic [ARSlotW-1:0] IDX_S = ARSlotW'(gs);
        assign fc[gs] = sl_free_oh[gs] & IDX_S[bi];
        assign rc[gs] = sl_rmatch[gs]  & IDX_S[bi];
      end
      assign free_slot_enc[bi] = |fc;
      assign recv_slot_enc[bi] = |rc;
    end
    assign issue_slot   = ar_hold_q ? ar_hold_slot_q : free_slot_enc;
    assign receive_slot = recv_slot_enc;
    assign load_r_match = |sl_rmatch;
  end

  // Accumulate-C reader: prepare the next descriptor while the current R
  // burst drains. The cursor advances only on AR acceptance.
  logic [1:0] lc_plan_phase_q;
  logic [AddrWidth-1:0] lc_next_addr_q;
  logic [31:0] lc_plan_left_q, lc_plan_limit_q, lc_plan_stripe_q;
  // A10/A119: narrow beat-level stripe remainder off beat-aligned lc_plan_addr
  // (exact equivalent of dram_beats_in_stripe without 37-FO4 function billing).
  logic [31:0] lc_plan_stripe_c;
  if (NrChannels <= 1) begin : gen_lc_stripe_1ch
    assign lc_plan_stripe_c = 32'd255;
  end else if (ChanShift <= BeatAlignW) begin : gen_lc_stripe_tiny
    assign lc_plan_stripe_c = 32'd1;
  end else begin : gen_lc_stripe_nch
    localparam int unsigned LC_SBW = ChanShift - BeatAlignW;
    logic [LC_SBW:0] lc_rem_beats;
    assign lc_rem_beats = {1'b1, {LC_SBW{1'b0}}} - {1'b0, lc_plan_addr[ChanShift-1:BeatAlignW]};
    assign lc_plan_stripe_c = (lc_rem_beats == '0) ? 32'd1 :
                              (32'(lc_rem_beats) > 32'd255) ? 32'd255 : 32'(lc_rem_beats);
  end
  // Byte-sliced `lc_next_addr_q` + split `lc_plan_*` owners (<13 FO4!)
  wire [AddrWidth-1:0] lc_pc_aligned  = beat_align(pc_q);
  wire [AddrWidth-1:0] lc_addr_step_w = lc_next_addr_q + (AddrWidth'(lc_ar_beats) << BeatAlignW);
  wire lcp_p0_go = (state_q == ST_LC) && (lc_plan_phase_q == 2'd0) && (lc_issued_q < lc_beats_q);
  wire lcp_p1_go = (state_q == ST_LC) && (lc_plan_phase_q == 2'd1);
  wire lcp_p2_go = (state_q == ST_LC) && (lc_plan_phase_q == 2'd2);

  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_lc_ad_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic nl_b, af_b, p0_b;
    assign nl_b = (state_q != ST_LC);
    assign af_b = (state_q == ST_LC) && lc_ar_fire;
    assign p0_b = lcp_p0_go;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lna_b
      if (!rst_ni)   lc_next_addr_q[HI:LO] <= '0;
      else if (nl_b) lc_next_addr_q[HI:LO] <= lc_pc_aligned[HI:LO];
      else if (af_b) lc_next_addr_q[HI:LO] <= lc_addr_step_w[HI:LO];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lpa_b
      if (!rst_ni)   lc_plan_addr[HI:LO] <= '0;
      else if (p0_b) lc_plan_addr[HI:LO] <= lc_next_addr_q[HI:LO];
    end
  end

  wire [31:0] lcp_left_w = lc_beats_q - lc_issued_q;
  wire        lcp_over_m = (|lc_plan_left_q[31:16]) || (lc_plan_left_q[15:0] > 16'(MaxBurstBeats));
  localparam logic [31:0] LCP_MAX_B = 32'(MaxBurstBeats);
  for (genvar b = 0; b < 4; b++) begin : gen_lc_w32_b
    logic p0_b, p1_b, ov_b;
    assign p0_b = lcp_p0_go;
    assign p1_b = lcp_p1_go;
    assign ov_b = lcp_over_m;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lcw
      if (!rst_ni) begin
        lc_plan_left_q[b*8 +: 8]   <= '0;
        lc_plan_limit_q[b*8 +: 8]  <= '0;
        lc_plan_stripe_q[b*8 +: 8] <= '0;
      end else begin
        if (p0_b) lc_plan_left_q[b*8 +: 8]   <= lcp_left_w[b*8 +: 8];
        if (p1_b) lc_plan_limit_q[b*8 +: 8]  <= ov_b ? LCP_MAX_B[b*8 +: 8] : lc_plan_left_q[b*8 +: 8];
        if (p1_b) lc_plan_stripe_q[b*8 +: 8] <= lc_plan_stripe_c[b*8 +: 8];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lc_plan_fsm
    if (!rst_ni) begin
      lc_plan_phase_q <= '0; lc_plan_beats <= '0;
    end else if (state_q != ST_LC) begin
      lc_plan_phase_q <= '0;
    end else begin
      unique case (lc_plan_phase_q)
        0: if (lc_issued_q < lc_beats_q) lc_plan_phase_q <= 1;
        1: lc_plan_phase_q <= 2;
        2: begin
          lc_plan_beats   <= (lc_plan_limit_q < lc_plan_stripe_q) ? lc_plan_limit_q[7:0] : lc_plan_stripe_q[7:0];
          lc_plan_phase_q <= 3;
        end
        3: if (lc_ar_fire) lc_plan_phase_q <= 0;
        default: lc_plan_phase_q <= 0;
      endcase
    end
  end

  // Decouple scalar `rd_ar_valid_s` / `rd_r_ready_s` / `lc_ar_fire` / `lc_r_fire` from
  // the 90-bit packed `read_req` struct (eliminates 51.05-FO4 struct-makespan union at L3155!)
  wire lc_ar_valid_w = (lc_plan_phase_q == 2'd3) && !lc_ar_busy_q && (lc_issued_q < lc_beats_q);
  wire lc_r_ready_w  = lc_ar_busy_q && !lc_buf_v_q;
  assign rd_ar_valid_s = load_active ? load_ar_offer : ((state_m1_q == ST_LC) && lc_ar_valid_w);
  assign rd_r_ready_s  = load_active ? load_r_ready  : ((state_m1_q == ST_LC) && lc_r_ready_w);

  logic [AddrWidth-1:0] rd_ar_addr_w;
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_rd_ar_ad_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic la_v, lb_v, lc_v;
    assign la_v =  la_act_q3 &&  (state_m1_q == ST_LA);
    assign lb_v =  la_act_q3 && !(state_m1_q == ST_LA);
    assign lc_v = !la_act_q3 &&  (state_m1_q == ST_LC);
    assign rd_ar_addr_w[HI:LO] = ({(HI-LO+1){la_v}} & ar_a_pre_addr[HI:LO]) |
                                 ({(HI-LO+1){lb_v}} & ar_b_pre_addr[HI:LO]) |
                                 ({(HI-LO+1){lc_v}} & lc_plan_addr[HI:LO]);
  end

  always_comb begin : present_read_channels
    read_req          = '0;
    read_req.ar.addr  = rd_ar_addr_w;
    read_req.ar.size  = (load_active || (state_m1_q == ST_LC)) ? axi_pkg::size_t'($clog2(BytesPerBeat)) : '0;
    read_req.ar.burst = (load_active || (state_m1_q == ST_LC)) ? axi_pkg::BURST_INCR : '0;
    read_req.ar.cache = (load_active || (state_m1_q == ST_LC)) ? axi_pkg::CACHE_MODIFIABLE : '0;
    read_req.ar.id    = (load_active && SplitArId) ? (ArIdBase + IdWidth'(issue_slot)) :
                        ((load_active || (state_m1_q == ST_LC)) ? IdWidth'(2) : '0);
    read_req.ar.len   = load_active ? axi_pkg::len_t'((load_a ? ar_a_pre_nb : ar_b_pre_nb) - 8'd1) :
                        ((state_m1_q == ST_LC) ? axi_pkg::len_t'(lc_plan_beats - 8'd1) : '0);
    read_req.ar_valid = rd_ar_valid_s;
    read_req.r_ready  = rd_r_ready_s;
  end
  assign load_ar_fire = load_ar_offer && axi_resp_s.ar_ready;
  assign load_r_fire  = load_r_ready  && axi_resp_s.r_valid;
  assign lc_ar_fire   = !load_active && (state_m1_q == ST_LC) && lc_ar_valid_w && axi_resp_s.ar_ready;
  assign lc_ar_beats  = lc_plan_beats;
  assign lc_r_fire    = !load_active && (state_m1_q == ST_LC) && lc_r_ready_w  && axi_resp_s.r_valid;
  assign lc_w_fire    = (state_m1_q == ST_LC) && lc_buf_v_q && (lc_e_q < lc_total_q);

  // R metadata is independent of AR issue. The accepted response owns its lane,
  // cursor and ID until the bank write edge.
  // Genvar one-hot bit-column OR gather over `ar_slot_q[receive_slot]` + byte-sliced `recv_rem_q`
  // (eliminates 30.95-FO4 dynamic `ar_slot_q[receive_slot]` read at L3060!)
  localparam int unsigned SLOT_W = $bits(ar_slot_q[0]);
  logic [MaxAROut-1:0] rslot_oh;
  logic [SLOT_W-1:0]   rslot_bits;
  for (genvar gs = 0; gs < MaxAROut; gs++) begin : gen_rslot_oh
    assign rslot_oh[gs] = (receive_slot == ARSlotW'(gs));
  end
  for (genvar b = 0; b < SLOT_W; b++) begin : gen_rslot_col
    logic [MaxAROut-1:0] scol;
    for (genvar gs = 0; gs < MaxAROut; gs++) begin : gen_gs
      assign scol[gs] = rslot_oh[gs] & ar_slot_q[gs][b];
    end
    assign rslot_bits[b] = |scol;
  end
  var type(ar_slot_q[0]) rslot_sel_w;
  assign rslot_sel_w = type(ar_slot_q[0])'(rslot_bits);

  localparam int unsigned ReceiveCountW = BeatAlignW + 1;
  logic receive_first, receive_fits;
  logic [ReceiveCountW-1:0] receive_room_n, receive_limit;
  assign receive_row   = SplitArId ? rslot_sel_w.row   : (load_a ? i_q : j_q);
  assign receive_col   = SplitArId ? rslot_sel_w.col   : t_q;
  assign receive_first = SplitArId ? rslot_sel_w.first : burst_first_q;
  assign receive_lane  = receive_first ?
      (SplitArId ? rslot_sel_w.lane0 : ar_head_lane) : BeatLaneW'(0);
  assign receive_rem   = SplitArId ? rslot_sel_w.rem   : recv_rem_q;
  assign receive_room  = 32'(BytesPerBeat) - 32'(receive_lane);
  assign receive_room_n= ReceiveCountW'(receive_room);
  if (BytesPerBeat > PeLanes) begin : gen_receive_cap
    assign receive_limit = receive_room_n > ReceiveCountW'(PeLanes) ?
        ReceiveCountW'(PeLanes) : receive_room_n;
  end else begin : gen_receive_no_cap
    assign receive_limit = receive_room_n;
  end
  wire rem_hi_z = (receive_rem[31:16] == 16'd0) && (receive_rem[15:ReceiveCountW] == '0);
  assign receive_fits  = rem_hi_z && (receive_rem[ReceiveCountW-1:0] < receive_limit);
  assign receive_count = receive_fits ? 32'(receive_rem[ReceiveCountW-1:0]) : 32'(receive_limit);
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      load_r_fire |-> receive_rem == k_bytes - receive_col);
  logic [31:0] r41_receive_ref;
  always_comb begin
    r41_receive_ref = receive_rem < receive_room ? receive_rem : receive_room;
    if (r41_receive_ref > PeLanes) r41_receive_ref = PeLanes;
  end
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      load_r_fire |-> receive_room <= 32'(BytesPerBeat) && receive_count == r41_receive_ref);
  // pragma translate_on

  // Algebraic simplification for `recv_rem_q` (`!SplitArId` only):
  // When `ns_rf_ev` holds, `take == min(recv_rem_q, receive_limit)`, so `recv_rem_q <= take`
  // <==> `recv_rem_q <= receive_limit`, and otherwise `recv_rem_q - take == recv_rem_q - receive_limit`!
  // Computes `recv_rem_q - receive_limit` off PURE FLOPS (ZERO `receive_fits`/`r_valid` in subtractor -> <=10 FO4!)
  logic [31:0] recv_rem_q;
  if (SplitArId) begin : gen_recv_rem_unused
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) recv_rem_q <= '0;
    end
  end else begin : gen_recv_rem_nosplit
    wire [BeatLaneW-1:0] ns_lane   = burst_first_q ? ar_head_lane : BeatLaneW'(0);
    wire [ReceiveCountW-1:0] ns_rm = ReceiveCountW'(32'(BytesPerBeat) - 32'(ns_lane));
    wire [ReceiveCountW-1:0] ns_lim= ((BytesPerBeat > PeLanes) && (ns_rm > ReceiveCountW'(PeLanes)))
                                   ? ReceiveCountW'(PeLanes) : ns_rm;
    wire [8:0]  rr_lo8  = {1'b0, recv_rem_q[7:0]} - {1'b0, 8'(ns_lim)};
    wire [23:0] rr_him1 = recv_rem_q[31:8] - 24'd1;
    wire [31:0] rx_rem_sub  = {rr_lo8[8] ? rr_him1 : recv_rem_q[31:8], rr_lo8[7:0]};
    wire        rr_hi_z     = (recv_rem_q[31:16] == 16'd0) && (recv_rem_q[15:8] == 8'd0);
    wire        rx_rem_wrap = rr_hi_z && (recv_rem_q[7:0] <= 8'(ns_lim));
    wire        ns_rf_ev    = la_act_q4 && (ar_inflight_q != '0) && axi_resp_s.r_valid;
    for (genvar b = 0; b < 4; b++) begin : gen_b
      logic nl_b, rf_b, wr_b;
      assign nl_b = !la_act_q4;
      assign rf_b = ns_rf_ev;
      assign wr_b = rx_rem_wrap;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_rr_b
        if (!rst_ni)   recv_rem_q[b*8 +: 8] <= '0;
        else if (nl_b) recv_rem_q[b*8 +: 8] <= k_bytes[b*8 +: 8];
        else if (rf_b) recv_rem_q[b*8 +: 8] <= wr_b ? k_bytes[b*8 +: 8] : rx_rem_sub[b*8 +: 8];
      end
    end
  end

  // r23: static per-bank write routing. Beat byte p lands in bank
  // (col + p) mod PeLanes, so bank b takes byte p_b = (b - col_lane) mod
  // PeLanes when p_b < count, at the word of (row, col) plus one when the
  // lane wrapped (b < col_lane). No dynamic write index and one shared word.
  logic [LaneW-1:0] rx_col_lane;
  logic [OperandBankAddrW-1:0] rx_a_word_c, rx_b_word_c;
  logic [ColW-1:0] rx_b_group;
  assign rx_col_lane = LaneW'(receive_col & 32'(PeLanes - 1));
  assign rx_a_word_c = a_bank_addr(receive_row, receive_col);
  assign rx_b_word_c = b_bank_addr(receive_col, receive_row);
  assign rx_b_group = col_grp(receive_row);
  // Buffer narrow `ReceiveCountW`-bit `rcnt_rx_g[PG]` per 8-lane group inside `gen_rx_fan`
  // (breaks 64-load broadcast on `receive_count` at L3238 -> <=14.5 FO4!)
  wire [ReceiveCountW-1:0] receive_count_n = receive_fits ? receive_rem[ReceiveCountW-1:0] : receive_limit;
  logic [N_PL_GRP-1:0]      lrf_rx_g, la_rx_g, lb_rx_g;
  logic [LaneW-1:0]         rcl_rx_g [N_PL_GRP];
  logic [BeatLaneW-1:0]     rln_rx_g [N_PL_GRP];
  logic [ReceiveCountW-1:0] rcnt_rx_g[N_PL_GRP];
  for (genvar pg = 0; pg < N_PL_GRP; pg++) begin : gen_rx_fan
    assign lrf_rx_g[pg]  = la_act_q2 && (ar_inflight_q != '0) && axi_resp_s.r_valid && (!SplitArId || load_r_match);
    assign la_rx_g[pg]   = (state_m1_q == ST_LA);
    assign lb_rx_g[pg]   = (state_m1_q == ST_LB);
    assign rcl_rx_g[pg]  = rx_col_lane;
    assign rln_rx_g[pg]  = receive_lane;
    assign rcnt_rx_g[pg] = receive_count_n;
  end
  for (genvar b = 0; b < PeLanes; b++) begin : gen_rx_bank
    localparam int PG = b / 8;
    logic [LaneW-1:0] lane_off;
    logic live, carry;
    logic [7:0] byte_c;
    assign lane_off = LaneW'(b) - rcl_rx_g[PG];
    assign live     = lrf_rx_g[PG] && (ReceiveCountW'(lane_off) < rcnt_rx_g[PG]);
    assign carry    = (LaneW'(b) < rcl_rx_g[PG]);
    assign byte_c   = byte_from_beat(axi_resp_s.r.data,
                                     BeatLaneW'(32'(rln_rx_g[PG]) + 32'(lane_off)));
    assign a_w_req[b]  = live && la_rx_g[PG];
    assign a_w_addr[b] = rx_a_word_c + OperandBankAddrW'(carry);
    assign a_w_data[b] = byte_c;
    for (genvar g = 0; g < OutCols; g++) begin : gen_rx_group
      assign b_w_req[g][b]  = live && lb_rx_g[PG] && (rx_b_group == ColW'(g));
      assign b_w_addr[g][b] = rx_b_word_c + OperandBankAddrW'(carry);
      assign b_w_data[g][b] = byte_c;
    end
  end
  // pragma translate_off
  always @(negedge clk_i) if (rst_ni && load_r_fire) begin
    for (int unsigned p = 0; p < PeLanes; p++) begin
      automatic logic [LaneW-1:0] bank;
      if (32'(p) < receive_count) begin
        bank = t_bank(receive_col + 32'(p));
        if (load_a) begin
          assert (a_w_req[bank] && a_w_addr[bank] == a_bank_addr(receive_row, receive_col + 32'(p)) &&
                  a_w_data[bank] == byte_from_beat(axi_resp_s.r.data, BeatLaneW'(32'(receive_lane) + p)))
            else $error("r23 A bank write routing differs for byte %0d", p);
        end else begin
          assert (b_w_req[rx_b_group][bank] &&
                  b_w_addr[rx_b_group][bank] == b_bank_addr(receive_col + 32'(p), receive_row))
            else $error("r23 B bank write routing differs for byte %0d", p);
        end
      end
    end
  end
  // pragma translate_on

  // A38/A118: ar_inflight_q and burst_first_q are already zero in ST_IDLE and
  // ST_CHK (whether bad_job holds or not), so removing !bad_job severs the
  // 40.4-FO4 bad_job -> ar_inflight_d/burst_first_d cone; local acct_r_fire
  // avoids load_r_fire's bank-write fanout broadcast.
  // A118 PushSelect on `ar_inflight_d` & `burst_first_d` + direct `acct_r_fire` without
  // redundant `!r_valid` term (eliminates 44.32-FO4 chain at L3297-3301 -> <=16 FO4!)
  logic acct_clr, acct_r_fire, acct_r_last, acct_ar_inc, acct_r_dec;
  assign acct_clr    = (state_m1_q == ST_IDLE) || (state_m1_q == ST_CHK);
  wire   acct_inf_nz = (ar_inflight_q != '0);
  wire   acct_inf_gt1= (ar_inflight_q > AROutW'(1));
  wire [AROutW-1:0] acct_inf_p1 = ar_inflight_q + AROutW'(1);
  wire [AROutW-1:0] acct_inf_m1 = ar_inflight_q - AROutW'(1);
  assign acct_r_fire = la_act_q5 && acct_inf_nz && axi_resp_s.r_valid && (!SplitArId || load_r_match);
  assign acct_r_last = acct_r_fire && axi_resp_s.r.last;
  wire   acct_ar_f   = load_ar_offer && axi_resp_s.ar_ready;
  assign acct_ar_inc = la_act_q5 &&  acct_ar_f && !acct_r_last;
  assign acct_r_dec  = la_act_q5 && !acct_ar_f &&  acct_r_last;
  assign ar_inflight_d = acct_clr ? '0 :
                         (({AROutW{acct_ar_inc}} & acct_inf_p1) |
                          ({AROutW{acct_r_dec}}  & acct_inf_m1) |
                          ({AROutW{!acct_ar_inc && !acct_r_dec}} & ar_inflight_q));
  wire bf_set1 = acct_ar_f && (acct_r_last || !acct_inf_nz);
  wire bf_clr0 = acct_r_fire && !axi_resp_s.r.last;
  wire bf_dec  = acct_r_last && !acct_ar_f;
  assign burst_first_d = !acct_clr && (la_act_q5
                         ? (!bf_clr0 && (bf_set1 || (bf_dec ? acct_inf_gt1 : burst_first_q)))
                         : burst_first_q);
  logic load_complete_q, load_done_event;
  // Completion belongs to accepted descriptors, for ordered and split IDs.
  // Keep the terminal event through the seed-product join, even after the
  // legacy issue cursor has reset on load_done. No R/write cycle is added.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) load_all_issued_q <= 1'b0;
    else if (!load_active || state_d != state_q) load_all_issued_q <= 1'b0;
    else if (load_ar_fire && ar_plan_terminal_q) load_all_issued_q <= 1'b1;
  end
  assign load_empty_after =
      (ar_inflight_q == '0 && load_ar_fire == (load_r_fire && axi_resp_s.r.last)) ||
      (ar_inflight_q == AROutW'(1) && load_r_fire && axi_resp_s.r.last && !load_ar_fire);
  assign load_done_event = load_active && load_empty_after &&
      (load_all_issued_q || (load_ar_fire && ar_plan_terminal_q));
  // A short panel can finish before the seed-product window. Preserve the
  // receive completion while that join holds this load state; do not reissue it.
  assign load_done = load_complete_q || load_done_event;
  // pragma translate_off
`ifdef G6LC_AI_HYP_R20_CHECK
  logic r20_done_ref_q, r20_done_new_q, r20_done_check_q;
  int unsigned r20_load_checks;
  typedef struct packed {
    logic [31:0] state, m, n, kb, row, col, count, issue_row, issue_col, inflight, inflight_next;
    logic ar_fire, r_fire, r_last, all_issued, terminal, complete, done_event;
  } r20_load_sample_t;
  r20_load_sample_t r20_sample_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : sample_r20_completion
    logic [31:0] issued_next;
    if (!rst_ni) begin
      r20_done_ref_q <= 1'b0; r20_done_new_q <= 1'b0; r20_done_check_q <= 1'b0;
      r20_load_checks <= 0;
      r20_sample_q <= '0;
    end else begin
      issued_next = (load_a ? ar_i_q : ar_j_q) +
          32'(load_ar_fire && (load_a ? ar_a_pre_row_last : ar_b_pre_row_last));
      r20_done_ref_q <= load_complete_q || (load_active && (SplitArId ?
          (issued_next >= (load_a ? m_q : n_q) && ar_inflight_d == '0) :
          (load_r_fire && receive_col + receive_count >= k_bytes &&
           receive_row + 32'd1 == (load_a ? m_q : n_q))));
      r20_done_new_q <= load_done;
      r20_done_check_q <= load_active;
      r20_sample_q <= '{
        state: 32'(state_q), m: m_q, n: n_q, kb: k_bytes,
        row: receive_row, col: receive_col, count: receive_count,
        issue_row: (load_a ? ar_i_q : ar_j_q), issue_col: ar_t_q,
        inflight: 32'(ar_inflight_q), inflight_next: 32'(ar_inflight_d),
        ar_fire: load_ar_fire, r_fire: load_r_fire, r_last: axi_resp_s.r.last,
        all_issued: load_all_issued_q, terminal: ar_plan_terminal_q,
        complete: load_complete_q, done_event: load_done_event};
      if (load_active) r20_load_checks <= r20_load_checks + 1;
    end
  end
  always @(negedge clk_i) if (rst_ni && r20_done_check_q)
    assert (r20_done_new_q == r20_done_ref_q)
      else $fatal(1, "r20 load completion diverged from r19: state=%0d m/n/kb=%0d/%0d/%0d recv=%0d/%0d/%0d issue=%0d/%0d inflight=%0d->%0d ar/r/last=%b%b%b issued/terminal=%b%b complete/event=%b%b ref/new=%b%b",
          r20_sample_q.state, r20_sample_q.m, r20_sample_q.n, r20_sample_q.kb,
          r20_sample_q.row, r20_sample_q.col, r20_sample_q.count,
          r20_sample_q.issue_row, r20_sample_q.issue_col,
          r20_sample_q.inflight, r20_sample_q.inflight_next,
          r20_sample_q.ar_fire, r20_sample_q.r_fire, r20_sample_q.r_last,
          r20_sample_q.all_issued, r20_sample_q.terminal,
          r20_sample_q.complete, r20_sample_q.done_event, r20_done_ref_q, r20_done_new_q);
  final $display("[r20] load_checks=%0d", r20_load_checks);
`endif
  // pragma translate_on
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) load_complete_q <= 1'b0;
    else if (!load_active || state_d != state_q) load_complete_q <= 1'b0;
    else if (load_done_event) load_complete_q <= 1'b1;
  end

  assign ar_lane_push_en = load_ar_fire;
  assign ar_lane_push = load_a ? ar_a_pre_lane : ar_b_pre_lane;
  assign ar_lane_pop_en = load_r_fire && axi_resp_s.r.last;
  assign ar_slot_we = SplitArId && load_ar_fire;
  assign ar_slot_widx = issue_slot;
  assign ar_slot_push_row = load_a ? ar_i_q : ar_j_q;
  assign ar_slot_push_col = ar_t_q;
  assign ar_slot_r_en = SplitArId && load_r_fire;
  assign ar_slot_ridx = receive_slot;
  assign ar_slot_r_last = axi_resp_s.r.last;
  assign ar_slot_ntake = receive_count;
  // A118/A146: direct per-operand R-fire predicates skip load_active ->
  // load_r_ready -> load_r_fire fanout (under axi_resp_s.r_valid,
  // (!SplitArId || !r_valid || load_r_match) reduces identically to (!SplitArId || load_r_match)).
  logic la_r_fire, lb_r_fire;
  assign la_r_fire = (state_m1_q == ST_LA) && (ar_inflight_q != '0) &&
                     axi_resp_s.r_valid && (!SplitArId || load_r_match);
  assign lb_r_fire = (state_m1_q == ST_LB) && (ar_inflight_q != '0) &&
                     axi_resp_s.r_valid && (!SplitArId || load_r_match);
  assign la_n_d = la_r_fire ? receive_count[7:0] : 8'd0;
  assign lb_n_d = lb_r_fire ? receive_count[7:0] : 8'd0;

  wire lar_f_cur  = load_ar_offer && axi_resp_s.ar_ready;
  wire cur_rst_ev = (state_m1_q == ST_CHK) || ((state_m1_q == ST_LA) && load_complete_q);
  wire [31:0] ar_i_inc = ar_i_q + 32'd1;
  wire [31:0] ar_j_inc = ar_j_q + 32'd1;
  wire [31:0] ar_t_inc = ar_t_q + ar_plan_elems_q;

  assign ar_i_en = cur_rst_ev || (lar_f_cur && ar_plan_last_q &&  (state_m1_q == ST_LA));
  assign ar_j_en = cur_rst_ev || (lar_f_cur && ar_plan_last_q && !(state_m1_q == ST_LA));
  assign ar_t_en = cur_rst_ev || lar_f_cur;
  for (genvar b = 0; b < 4; b++) begin : gen_adv_ic_b
    logic cr_b, tz_b;
    assign cr_b = cur_rst_ev;
    assign tz_b = cur_rst_ev || ar_plan_last_q;
    assign ar_i_d[b*8 +: 8] = cr_b ? 8'd0 : ar_i_inc[b*8 +: 8];
    assign ar_j_d[b*8 +: 8] = cr_b ? 8'd0 : ar_j_inc[b*8 +: 8];
    assign ar_t_d[b*8 +: 8] = tz_b ? 8'd0 : ar_t_inc[b*8 +: 8];
  end

  assign store_active = (state_m0_q == ST_STC) ||
      ((state_m0_q == ST_MAC) && DualCRead && (DataWidth >= 64) && !acc_mode_q &&
       (dot_pending_q == '0) && trail_ready);
  // Use low-fanout registered `sp_q1` companion instead of `!n_q[0]` (`27.80 -> <=6 FO4`!)
  assign store_pair = sp_q1;

  // Precompute `m_m1_q = max(0, m - 1)` at `job_kick` + fast `stc_last_row` (<9 FO4!)
  logic [31:0] m_m1_q;
  logic        stc_last_row;
  assign stc_last_row    = (m_m0_q == 32'd0) || (stc_i_q >= m_m1_q);
  assign store_rows_done = stc_last_row && stc_row_done;

  // Replicated low-fanout `mac_quiet` copies (`mq_sr0`, `mq_sr1`, `mq_fsm`) + flat OR-of-ANDs
  // on `stc_w_left_d`, `w_sent_d`, `stc_elem_d`, `stc_i_en` (`33.50 -> <=16 FO4`!)
  wire mq_pipe_busy = rd_v_q | sum_v_q | s1_v_q | commit_v_q | (use_s2 & s2_v_q);
  wire mq_pend_zero = (dot_pending_q == '0);
  logic mac_quiet, mq_sr0, mq_sr1;
  assign mac_quiet = !rows_left_q & mq_pend_zero & !mq_pipe_busy;
  assign mq_sr0    = !rows_left_q & mq_pend_zero & !mq_pipe_busy;
  assign mq_sr1    = !rows_left_q & mq_pend_zero & !mq_pipe_busy;

  logic store_reset_b;
  assign store_reset   = (state_m0_q == ST_IDLE) |
      ((state_m0_q == ST_MAC) & (!DualCRead | acc_mode_q) & mq_sr0);
  assign store_reset_b = (state_m2_q == ST_IDLE) |
      ((state_m2_q == ST_MAC) & (!DualCRead | acc_mode_q) & mq_sr1);

  g6lc_ai_gemm_store_plan #(
    .AddrWidth(AddrWidth), .DataWidth(DataWidth), .NrChannels(NrChannels),
    .ChanShift(ChanShift), .MaxBurstBeats(MaxBurstBeats), .ShiftW(StoreShW)
  ) i_store_plan (
    .clk_i, .rst_ni, .job_start_i(state_q == ST_IDLE && start_i),
    .base_i(ptr_c_i), .pitch_words_i(ldc_i == 0 ? n_i : 32'(ldc_i)),
    .request_i(store_active && !aw_sent_q), .retire_i(store_b_fire),
    .retire_row_i(stc_row_done),
    .retire_words_i(store_retire_elems),
    .n_i(n_q), .column_i(stc_j_q), .committed_i(c_cols_done_q),
    .row_complete_i(state_q == ST_STC || stc_i_q < 32'(c_rows_done_q)),
    .pair_i(store_pair), .wide_i(wide_c_q), .word_shift_i(wsh_q),
    .valid_o(store_plan_valid), .addr_o(c_store_addr), .beats_o(store_beats)
  );
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      store_plan_valid |-> c_store_addr == c_addr(pc_q, stc_i_q, stc_j_q, ldc_eff));
  // pragma translate_on
  assign store_beats_done = 32'(w_fetch_q);
  assign store_beat_addr = 32'(c_store_addr) +
                          (store_beats_done << (32'd2 + 32'(wsh_q)));
  logic w_payload_valid_q, w_payload_last_q, w_payload_available;
  logic [DataWidth-1:0] w_payload_q;
  logic [BytesPerBeat-1:0] w_mask_q;
  logic [BeatLaneW-1:0] w_lane_q;
  // The planner clamps bursts to 255 beats, so the fetch compare is 9 bits.
  // r127-t: `w_fetch_q == 0` is `w_fetch_q < 1` unsigned, so the pair/single
  // arm select moves inside the threshold -- one 9-bit compare instead of a
  // compare, a compare and a mux. Identical for every (w_fetch_q, store_beats).
  assign w_fetch_needed = store_plan_valid &&
      (w_fetch_q < (store_pair ? store_beats[8:0] : 9'd1));
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni) store_plan_valid |-> store_beats < 32'd512);
  // pragma translate_on
  assign w_payload_available = w_fetch_needed && (!store_pair ||
      (aw_sent_q && (DualCRead || (c_pair_hold_q && !w_payload_valid_q))));
  // A146: per-byte replicated select on 32-bit w_column_q restart value
  // (avoids 32-load broadcast on (state_q == ST_IDLE && start_i) in always_ff).
  logic [31:0] w_col_restart_n;
  for (genvar bi = 0; bi < 4; bi++) begin : gen_wcol_restart
    logic sel_idle_start_b;
    assign sel_idle_start_b = (state_q == ST_IDLE) && start_i;
    assign w_col_restart_n[bi*8 +: 8] = sel_idle_start_b ? 8'd0 : stc_j_d[bi*8 +: 8];
  end
  // Fetch advances on raw capture, independently of AXI retirement. Therefore
  // drain+refill captures the next bank word and sustains one beat per cycle.
  // Both cursors are bounded by the same immutable, committed-credit plan.
  // Split `w_payload_q` & `w_mask_q` (byte-sliced!) out of `w_payload_valid_q`/`w_fetch_q`/`w_column_q`
  // (eliminates 31.70-FO4 576-bit `w_payload_available` broadcast at L3298/L3372!)
  wire wp_clr_ev = ((state_q == ST_IDLE) && start_i) || store_b_fire;
  wire wp_step   = !wp_clr_ev && (!w_payload_valid_q || axi_resp_s.w_ready);
  wire wp_load   = wp_step && w_payload_available;
  wire [31:0] w_col_inc_w = w_column_q + (32'd1 << wsh_q);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wp_ctrl
    if (!rst_ni) begin
      w_payload_valid_q <= 1'b0; w_payload_last_q <= 1'b0;
      w_lane_q <= '0; w_fetch_q <= '0;
    end else if (wp_clr_ev) begin
      w_payload_valid_q <= 1'b0;
      w_fetch_q         <= '0;
    end else if (!w_payload_valid_q || axi_resp_s.w_ready) begin
      w_payload_valid_q <= w_payload_available;
      if (w_payload_available) begin
        w_fetch_q        <= w_fetch_q + 9'd1;
        w_payload_last_q <= !store_pair || ((32'(w_fetch_q) + 32'd1) == store_beats);
        w_lane_q         <= BeatLaneW'(store_pair ? store_beat_addr : 32'(c_store_addr));
      end
    end
  end

  for (genvar b = 0; b < 4; b++) begin : gen_wcol_q_b
    logic cl_b, wl_b;
    assign cl_b = wp_clr_ev;
    assign wl_b = wp_load;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wc_b
      if (!rst_ni)   w_column_q[b*8 +: 8] <= '0;
      else if (cl_b) w_column_q[b*8 +: 8] <= w_col_restart_n[b*8 +: 8];
      else if (wl_b) w_column_q[b*8 +: 8] <= w_col_inc_w[b*8 +: 8];
    end
  end

  wire [BytesPerBeat-1:0] wp_mask_n = !store_pair ? BytesPerBeat'(4'hf) :
                                      (wide_c_q ? {BytesPerBeat{1'b1}} : BytesPerBeat'(8'hff));
  for (genvar bg = 0; bg < (BytesPerBeat + 7) / 8; bg++) begin : gen_wmask_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < BytesPerBeat) ? (LO + 7) : (BytesPerBeat - 1);
    logic wl_b;
    assign wl_b = wp_load;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wm_b
      if (!rst_ni)   w_mask_q[HI:LO] <= '0;
      else if (wl_b) w_mask_q[HI:LO] <= wp_mask_n[HI:LO];
    end
  end

  logic [DataWidth-1:0] wp_data_n;
  if (!DualCRead) begin : gen_wpd_1r
    wire [DataWidth-1:0] wp_sgl  = DataWidth'(c_r0_data);
    wire [DataWidth-1:0] wp_pair = DataWidth'({c_r0_data, c_lo_q});
    for (genvar b = 0; b < (DataWidth / 8); b++) begin : gen_b
      logic sp_b;
      assign sp_b = store_pair;
      assign wp_data_n[b*8 +: 8] = sp_b ? wp_pair[b*8 +: 8] : wp_sgl[b*8 +: 8];
    end
  end else begin : gen_wpd_2r
    for (genvar w = 0; w < (DataWidth / 32); w++) begin : gen_w
      for (genvar b = 0; b < 4; b++) begin : gen_b
        logic sp_b, wc_b;
        assign sp_b = store_pair;
        assign wc_b = wide_c_q;
        wire [7:0] sgl_b = (w == 0) ? c_r0_data[b*8 +: 8] : 8'd0;
        wire [7:0] pr_b  = ((w < 2) || wc_b) ? c_rx_data[w][b*8 +: 8] : 8'd0;
        assign wp_data_n[w*32 + b*8 +: 8] = sp_b ? pr_b : sgl_b;
      end
    end
  end
  for (genvar b = 0; b < (DataWidth / 8); b++) begin : gen_wpq_b
    logic wl_b;
    assign wl_b = wp_load;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wp_b
      if (!rst_ni)   w_payload_q[b*8 +: 8] <= '0;
      else if (wl_b) w_payload_q[b*8 +: 8] <= wp_data_n[b*8 +: 8];
    end
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      w_fetch_needed |-> w_column_q == stc_j_q + (32'(w_fetch_q) << wsh_q));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      store_plan_valid && store_pair && aw_sent_q |->
      w_fetch_q <= store_beats[8:0] &&
      stc_w_left_q <= store_beats[8:0] &&
      w_fetch_q >= store_beats[8:0] - stc_w_left_q &&
      w_fetch_q - (store_beats[8:0] - stc_w_left_q) == 9'(w_payload_valid_q));
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      w_payload_valid_q && !axi_resp_s.w_ready |=>
      w_payload_valid_q && $stable({w_payload_q, w_mask_q, w_lane_q, w_payload_last_q}));
`ifdef G6LC_AI_HYP_R19
  int unsigned g6lc_ai_w_refills;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) g6lc_ai_w_refills <= 0;
    else if (w_payload_valid_q && axi_resp_s.w_ready && w_payload_available)
      g6lc_ai_w_refills <= g6lc_ai_w_refills + 1;
  end
  final $display("[r19] elastic_w_refills=%0d", g6lc_ai_w_refills);
`endif
  // pragma translate_on
  // Decouple scalar `st_aw_valid_s` / `st_w_valid_s` / `st_b_ready_s` from 600-bit `store_req` struct
  // + byte-lane constant shift network for `w_payload_q << (8 * w_lane_q)` (<13 FO4 vs 37.00 at L3652!)
  assign st_aw_valid_s = store_plan_valid && !aw_sent_q;
  assign st_w_valid_s  = store_plan_valid && w_payload_valid_q;
  // Use registered `sp_q2` & `n_m1_q` + `store_reset_b` + 16-bit chunked compares
  // (eliminates 36.55-FO4 `stc_i_en` / `stc_w_left_d` / `stc_elem_d` cones at L3704-3711!)
  assign st_b_ready_s  = store_plan_valid && aw_sent_q && (sp_q2 ? (stc_w_left_q == '0) : w_sent_q);

  for (genvar db = 0; db < BytesPerBeat; db++) begin : gen_sw_place
    wire [BeatLaneW:0] src_idx = {1'b0, BeatLaneW'(db)} - {1'b0, w_lane_q};
    wire               in_rng  = !src_idx[BeatLaneW];
    wire [BeatLaneW-1:0] si    = src_idx[BeatLaneW-1:0];
    assign store_word.strb[db]        = in_rng ? w_mask_q[si] : 1'b0;
    assign store_word.data[db*8 +: 8] = in_rng ? w_payload_q[si*8 +: 8] : 8'd0;
  end

  always_comb begin : present_store_channels
    store_req          = '0;
    store_req.aw.id    = IdWidth'(2);
    store_req.aw.addr  = c_store_addr;
    store_req.aw.burst = axi_pkg::BURST_INCR;
    store_req.aw.size  = sp_q2 ? axi_pkg::size_t'(32'd2 + 32'(wsh_q)) : axi_pkg::size_t'(2);
    store_req.aw.len   = sp_q2 ? axi_pkg::len_t'(store_beats - 32'd1) : '0;
    store_req.w.data   = store_word.data;
    store_req.w.strb   = store_word.strb;
    store_req.w.last   = w_payload_last_q;
    store_req.aw_valid = st_aw_valid_s;
    store_req.w_valid  = st_w_valid_s;
    store_req.b_ready  = st_b_ready_s;
  end
  assign store_b_fire       = st_b_ready_s && axi_resp_s.b_valid;
  assign store_retire_elems = sp_q2 ? stc_elem_q : 16'd1;

  // Direct A134 precomputed `(n_m1_q - stc_elem_q)` / `stc_j_q >= (n_m1_q - 1)` compare
  // + flat OR-of-ANDs for `stc_w_left_d`, `w_sent_d`, `stc_i_en` (`33.50/32.20 -> <=15 FO4`!)
  logic [31:0] stc_j_next_pair, stc_j_next_sgl;
  logic        stc_rdone_pair, stc_rdone_sgl;
  wire [16:0] sjp_lo     = {1'b0, stc_j_q[15:0]} + {1'b0, stc_elem_q};
  wire [15:0] stcj_hi_p1 = stc_j_q[31:16] + 16'd1;
  assign stc_j_next_pair = {sjp_lo[16] ? stcj_hi_p1 : stc_j_q[31:16], sjp_lo[15:0]};
  wire [16:0] sjs_lo     = {1'b0, stc_j_q[15:0]} + 17'd1;
  assign stc_j_next_sgl  = {sjs_lo[16] ? stcj_hi_p1 : stc_j_q[31:16], sjs_lo[15:0]};

  // Fast carry-select `>= n_m1_q` without waiting on `stcj_hi_p1` serial mux->compare:
  wire hi_gt_n  = (stc_j_q[31:16] >  n_m1_q[31:16]);
  wire hi_eq_n  = (stc_j_q[31:16] == n_m1_q[31:16]);
  wire hi1_ge_n = (stcj_hi_p1     >  n_m1_q[31:16]) || ((stcj_hi_p1 == n_m1_q[31:16]) && (sjp_lo[15:0] >= n_m1_q[15:0]));
  wire hi0_ge_n = hi_gt_n || (hi_eq_n && (sjp_lo[15:0] >= n_m1_q[15:0]));
  assign stc_rdone_pair = sjp_lo[16] ? hi1_ge_n : hi0_ge_n;

  wire hs1_ge_n = (stcj_hi_p1     >  n_m1_q[31:16]) || ((stcj_hi_p1 == n_m1_q[31:16]) && (sjs_lo[15:0] >= n_m1_q[15:0]));
  wire hs0_ge_n = hi_gt_n || (hi_eq_n && (sjs_lo[15:0] >= n_m1_q[15:0]));
  assign stc_rdone_sgl  = sjs_lo[16] ? hs1_ge_n : hs0_ge_n;

  wire sp_stc_w       = sp_q2;
  assign stc_j_next   = sp_stc_w ? stc_j_next_pair : stc_j_next_sgl;
  assign stc_row_done = sp_stc_w ? stc_rdone_pair  : stc_rdone_sgl;

  wire st_aw_fire = st_aw_valid_s && axi_resp_s.aw_ready;
  wire st_w_fire  = st_w_valid_s  && axi_resp_s.w_ready;
  wire wleft_nz   = (stc_w_left_q != 9'd0);
  wire wleft_is1  = (stc_w_left_q == 9'd1);
  wire [8:0] wleft_m1 = stc_w_left_q - 9'd1;
  wire st_lo_hold = store_plan_valid && sp_stc_w && aw_sent_q && wleft_nz &&
                    !DualCRead && !c_pair_hold_q;

  wire sr_or_bf        = store_reset || store_b_fire;
  assign aw_sent_d     = !sr_or_bf && (st_aw_fire || aw_sent_q);
  wire ws_set          = st_w_fire && (!sp_stc_w || wleft_is1);
  wire ws_clr          = sr_or_bf  || (st_aw_fire && sp_stc_w);
  assign w_sent_d      = !ws_clr && (ws_set || w_sent_q);
  wire cph_clr         = sr_or_bf || ((st_w_fire && !DualCRead || st_aw_fire) && sp_stc_w);
  assign c_pair_hold_d = !cph_clr && (st_lo_hold || c_pair_hold_q);
  assign c_lo_we_d     = st_lo_hold;

  wire wl_dec  = !store_reset_b &&  st_w_fire  && sp_stc_w;
  wire wl_load = !store_reset_b && !wl_dec     && st_aw_fire && sp_stc_w;
  wire wl_keep = !store_reset_b && !wl_dec     && !wl_load;
  assign stc_w_left_d  = ({9{wl_dec}}  & wleft_m1)         |
                         ({9{wl_load}} & store_beats[8:0]) |
                         ({9{wl_keep}} & stc_w_left_q);

  wire [15:0] stc_elem_aw = sp_stc_w ? (store_beats[15:0] << wsh_q) : 16'd1;
  for (genvar hb = 0; hb < 2; hb++) begin : gen_stcel_d_b
    wire el_clr  = store_reset_b || store_b_fire;
    wire el_load = !el_clr && st_aw_fire;
    wire el_keep = !el_clr && !st_aw_fire;
    assign stc_elem_d[hb*8 +: 8] = ({8{el_load}} & stc_elem_aw[hb*8 +: 8]) |
                                   ({8{el_keep}} & stc_elem_q[hb*8 +: 8]);
  end
  assign stc_n_d       = sp_stc_w ? stc_elem_q : 16'd1;
  assign stc_i_en      = store_b_fire && stc_row_done;
  wire [31:0] stc_i_p1 = stc_i_q + 32'd1;
  assign stc_i_d       = stc_i_p1; // Note: `gen_stc_ij_b` already gates `stc_i_q <= stc_i_d` on `ie_b = stc_i_en`!
  assign stc_j_en      = store_b_fire;
  for (genvar b = 0; b < 4; b++) begin : gen_stcj_d_b
    logic bf_b, rd_b, sp_b;
    assign bf_b = store_b_fire;
    assign rd_b = stc_row_done;
    assign sp_b = sp_stc_w;
    wire [7:0] jn_b = sp_b ? stc_j_next_pair[b*8 +: 8] : stc_j_next_sgl[b*8 +: 8];
    assign stc_j_d[b*8 +: 8] = bf_b ? (rd_b ? 8'd0 : jn_b) : stc_j_q[b*8 +: 8];
  end

  always_comb begin : assemble_axi_request
    axi_req_d = '0;
    axi_req_d.ar = read_req.ar;
    axi_req_d.ar_valid = read_req.ar_valid;
    axi_req_d.r_ready = read_req.r_ready;
    axi_req_d.aw = store_req.aw;
    axi_req_d.aw_valid = store_req.aw_valid;
    axi_req_d.w = store_req.w;
    axi_req_d.w_valid = store_req.w_valid;
    axi_req_d.b_ready = store_req.b_ready;
  end

  // FSM depends on completion events, not on fields assigned in channel blocks.
  // Resident operands skip A/B traffic, never the C seed of an accumulate job.
  // Use `state_m3_q`, `m_m0_q`, `n_m0_q`, `k_m1_q` + 16-bit carry-select on MAC step bounds
  // (<16 FO4 across `state_d`, `mac_last_q`, `t_zero_q`, `rows_left_q`, `issue_now`!)
  // Single low-fanout `unique case (state_m3_q)` for `state_d` + 2 buffered `state_d` wires (<17 FO4!)
  state_e compute_entry;
  assign compute_entry = !acc_m0_q ? ST_MAC : (lc_mul_ready_q ? ST_LC : state_m3_q);
  wire stc_ge_m = (stc_i_q[31:16] > m_m0_q[31:16]) ||
                  ((stc_i_q[31:16] == m_m0_q[31:16]) && (stc_i_q[15:0] >= m_m0_q[15:0]));
  wire chk_ra_ok = ReuseAEn && reuse_a_skip_q && reuse_a_safe && !reuse_a_invalidate_i;

  always_comb begin : advance_job
    state_d = state_m3_q;
    unique case (state_m3_q)
      ST_IDLE: if (start_i)    state_d = (ReuseAEn || ReuseBEn) ? ST_PREP : ST_CHK;
      ST_PREP: if (span_valid) state_d = ST_CHK;
      ST_CHK: begin
        if (bad_job)        state_d = ST_DONE;
        else if (chk_ra_ok) state_d = skip_b ? compute_entry : ST_LB;
        else                state_d = ST_LA;
      end
      ST_LA: if (load_complete_q) state_d = skip_b ? compute_entry : ST_LB;
      ST_LB: if (load_complete_q) state_d = compute_entry;
      ST_LC: begin
        if (err_q)          begin if (!lc_ar_busy_q) state_d = ST_DONE; end
        else if (seed_done) state_d = ST_MAC;
      end
      ST_MAC: begin
        if (mac_quiet && stc_ge_m && !aw_sent_q)          state_d = ST_DONE;
        else if ((!DualCRead || acc_m0_q) && mac_quiet)   state_d = ST_STC;
      end
      ST_STC:  if (store_b_fire && store_rows_done) state_d = ST_DONE;
      ST_DONE: state_d = ST_IDLE;
      default: state_d = ST_IDLE;
    endcase
  end
  assign state_d_m01 = state_d;
  assign state_d_m23 = state_d;
  assign err_d = ((state_m3_q == ST_IDLE) && start_i) ? 1'b0 :
                 (((state_m3_q == ST_CHK) && bad_job) ||
                  (store_b_fire && axi_resp_s.b.resp[1]) ||
                  (lc_r_fire    && axi_resp_s.r.resp[1])) ? 1'b1 : err_q;

  // 16-bit carry-select on `t_q + mac_step` and `t_q + 2*mac_step` and `j_q + 2*cols_eff`!
  wire [16:0] tms1_lo = {1'b0, t_q[15:0]} + {1'b0, mac_step[15:0]};
  wire [31:0] tms1_w  = {tms1_lo[16] ? (t_q[31:16] + mac_step[31:16] + 16'd1) : (t_q[31:16] + mac_step[31:16]), tms1_lo[15:0]};
  wire [31:0] ms_x2   = {mac_step[30:0], 1'b0};
  wire [16:0] tms2_lo = {1'b0, t_q[15:0]} + {1'b0, ms_x2[15:0]};
  wire [31:0] tms2_w  = {tms2_lo[16] ? (t_q[31:16] + ms_x2[31:16] + 16'd1) : (t_q[31:16] + ms_x2[31:16]), tms2_lo[15:0]};
  wire        tms1_ge_k = (tms1_w >= k_m1_q);
  wire        tms2_ge_k = (tms2_w >= k_m1_q);
  wire        ms_ge_k   = (mac_step >= k_m1_q);

  logic mac_last_q, t_zero_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin mac_last_q <= 1'b0; t_zero_q <= 1'b1; end
    else if ((state_m2_q == ST_MAC) && rows_left_q) begin
      if (ph_q) begin
        mac_last_q <= tms1_ge_k ? ms_ge_k : tms2_ge_k;
        t_zero_q   <= tms1_ge_k;
      end
    end else begin
      mac_last_q <= ms_ge_k;
      t_zero_q   <= 1'b1;
    end
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == ST_MAC && i_q < m_q |-> mac_last_q == (t_q + mac_step >= k_q) && t_zero_q == (t_q == 0));
  // pragma translate_on

  assign pair_present = (j_pair_q < n_m0_q);
  wire [31:0] ce_x2   = acc_mode_q ? 32'd2 : 32'(OutCols << 1);
  wire [16:0] jce_lo  = {1'b0, j_q[15:0]} + {1'b0, ce_x2[15:0]};
  wire [31:0] jce_w   = {jce_lo[16] ? (j_q[31:16] + 16'd1) : j_q[31:16], jce_lo[15:0]};
  wire        jce_ge_n= (jce_w >= n_m0_q);
  wire [16:0] ip1_lo  = {1'b0, i_q[15:0]} + 17'd1;
  wire [31:0] ip1_w   = {ip1_lo[16] ? (i_q[31:16] + 16'd1) : i_q[31:16], ip1_lo[15:0]};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) rows_left_q <= 1'b0;
    else if ((state_m2_q == ST_MAC) && rows_left_q && ph_q && tms1_ge_k && jce_ge_n)
      rows_left_q <= (ip1_w < m_m0_q);
    else if (state_m2_q != ST_MAC)
      rows_left_q <= (i_q < m_m0_q);
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      state_q == ST_MAC |-> rows_left_q == (i_q < m_q));
  // pragma translate_on
  assign j_issue   = ph_q ? j_pair_q : j_q;
  assign issue_now = (state_m2_q == ST_MAC) && rows_left_q && (!ph_q || pair_present);
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_flags
    if (!rst_ni) begin
      rd_v_q <= 1'b0; rd_ph_q <= 1'b0; rd_first_q <= 1'b0; rd_last_q <= 1'b0;
    end else begin
      rd_v_q <= issue_now;
      if (issue_now) begin
        rd_ph_q <= ph_q; rd_first_q <= t_zero_q; rd_last_q <= mac_last_q;
      end
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_rd_tij_b
    logic in_b, ph_b;
    assign in_b = issue_now;
    assign ph_b = ph_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rtij_b
      if (!rst_ni) begin
        rd_t_q[b*8 +: 8] <= '0; rd_i_q[b*8 +: 8] <= '0; rd_j_q[b*8 +: 8] <= '0;
      end else if (in_b) begin
        rd_t_q[b*8 +: 8] <= t_q[b*8 +: 8];
        rd_i_q[b*8 +: 8] <= i_q[b*8 +: 8];
        rd_j_q[b*8 +: 8] <= ph_b ? j_pair_q[b*8 +: 8] : j_q[b*8 +: 8];
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ph_q
    if (!rst_ni) ph_q <= 1'b0;
    else         ph_q <= ((state_q == ST_MAC) && rows_left_q) ? !ph_q : 1'b0;
  end
  wire [31:0] j_pair_w = j_q + cols_eff;
  for (genvar b = 0; b < 4; b++) begin : gen_jp_b
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_jp_b
      if (!rst_ni) j_pair_q[b*8 +: 8] <= '0;
      else         j_pair_q[b*8 +: 8] <= j_pair_w[b*8 +: 8];
    end
  end

  assign issue_sum_now    = rd_v_q && !(DotPipeFloat && pe_float_en);
  assign dot_start        = rd_v_q && dot_pipe_en;
  assign dot_first_issue  = rd_v_q && rd_first_q;
  assign dot_last_issue   = rd_v_q && rd_last_q;
  assign sum_v_d          = issue_sum_now;
  assign sum_first_d      = issue_sum_now && rd_first_q;
  assign sum_last_d       = issue_sum_now && rd_last_q;
  assign sum_ph_d         = issue_sum_now && rd_ph_q;
  for (genvar b = 0; b < 4; b++) begin : gen_iss_ij_b
    logic rv_b, is_b;
    assign rv_b = rd_v_q;
    assign is_b = issue_sum_now;
    assign dot_i_issue[b*8 +: 8] = {8{rv_b}} & rd_i_q[b*8 +: 8];
    assign dot_j_issue[b*8 +: 8] = {8{rv_b}} & rd_j_q[b*8 +: 8];
    assign sum_i_d[b*8 +: 8]     = {8{is_b}} & rd_i_q[b*8 +: 8];
    assign sum_j_d[b*8 +: 8]     = {8{is_b}} & rd_j_q[b*8 +: 8];
  end
  for (genvar g = 0; g < OutCols; g++) begin : gen_sum_d_col
    assign sum_cv_d[g] = issue_sum_now && col_v_rd[g];
    for (genvar b = 0; b < 4; b++) begin : gen_b
      logic is_b;
      assign is_b = issue_sum_now;
      assign sum_d[g][b*8 +: 8] = {8{is_b}} & pe_sum[g][b*8 +: 8];
    end
  end

  // Use low-fanout `state_m2_q` mirror for `mac_state` + 2-level `OutCols` fanout tree (<11 FO4 vs 25.50 at L3841!)
  logic mac_state;
  assign mac_state = (state_m2_q == ST_MAC);
  logic [OutCols-1:0] ms_col_g;
  for (genvar g = 0; g < OutCols; g++) begin : gen_ms_col
    assign ms_col_g[g] = (state_m2_q == ST_MAC);
  end
  for (genvar st = 0; st < 2; st++) begin : gen_accumulate_set
    for (genvar g = 0; g < OutCols; g++) begin : gen_accumulate_partial
      logic update;
      assign update = use_s2 ? (s2_v_q && s2_cv_q[g] && (s2_ph_q == st))
                             : (s1_v_q && s1_cv_q[g] && (s1_ph_q == st));
      for (genvar b = 0; b < 4; b++) begin : gen_b
        logic ms_b, up_b;
        assign ms_b = ms_col_g[g];
        assign up_b = update;
        assign acc_d[st][g][b*8 +: 8] = {8{ms_b}} & (up_b ? mac_acc_next[g][b*8 +: 8] : acc_q[st][g][b*8 +: 8]);
      end
    end
  end
  // r21 commit token: the completed element is written from the accumulator
  // register on the edge after its last partial. The next element's first
  // partial may overwrite acc_q on that same edge; the bank samples the
  // retained value. The token owns publication, credit and drain decisions,
  // so the FP result never feeds the bank router combinationally.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      commit_v_q <= 1'b0; commit_i_q <= '0; commit_j_q <= '0; commit_cv_q <= '0; commit_ph_q <= 1'b0;
    end else begin
      // Fp32Pipe2 float jobs commit on the stage-2 window (one edge later);
      // default and int jobs keep the s1 window, so the C-write arbitration is
      // unchanged unless the deeper pipeline is explicitly enabled.
      commit_v_q <= use_s2 ? (s2_v_q && s2_last_q) : (s1_v_q && s1_last_q);
      if (use_s2 ? (s2_v_q && s2_last_q) : (s1_v_q && s1_last_q)) begin
        commit_i_q  <= use_s2 ? s2_i_q  : s1_i_q;
        commit_j_q  <= use_s2 ? s2_j_q  : s1_j_q;
        commit_ph_q <= use_s2 ? s2_ph_q : s1_ph_q;
        commit_cv_q <= use_s2 ? s2_cv_q : s1_cv_q;
      end
    end
  end
  // pragma translate_off
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      commit_v_q |-> !lc_w_fire && state_q == ST_MAC);
  // pragma translate_on
  always_comb begin : write_result_banks
    c_w_req = 1'b0; c_w_bank = '0; c_w_addr = '0; c_w_data = '0;
    for (int unsigned g = 0; g < OutCols; g++) begin
      c_wx_req[g] = 1'b0; c_wx_bank[g] = '0;
      c_wx_addr[g] = '0; c_wx_data[g] = '0;
    end
    if (commit_v_q) begin
      for (int unsigned g = 0; g < OutCols; g++) begin
        if (commit_cv_q[g]) begin
          if (g == 0) begin
            c_w_req = 1'b1; c_w_bank = c_bank(commit_j_q);
            c_w_addr = c_bank_addr(commit_i_q, commit_j_q); c_w_data = acc_q[commit_ph_q][0];
          end else begin
            c_wx_req[g] = 1'b1; c_wx_bank[g] = c_bank(commit_j_q + 32'(g));
            c_wx_addr[g] = c_bank_addr(commit_i_q, commit_j_q + 32'(g));
            c_wx_data[g] = acc_q[commit_ph_q][g];
          end
        end
      end
    end else if (lc_w_fire) begin
      c_w_req = 1'b1; c_w_bank = c_bank(lc_j_q);
      c_w_addr = c_bank_addr(lc_i_q, lc_j_q);
      c_w_data = lc_buf_q[32 * lc_word_q +: 32];
    end
  end
`else
  always_comb begin
    // Reference control for ablation; not part of the default r16 implementation.
    // defaults: idle banks + AXI
    for (int unsigned p = 0; p < PeLanes; p++) begin
      a_w_req[p]  = 1'b0;
      a_w_addr[p] = '0;
      a_w_data[p] = '0;
      for (int unsigned g = 0; g < OutCols; g++) begin
        b_w_req[g][p]  = 1'b0;
        b_w_addr[g][p] = '0;
        b_w_data[g][p] = '0;
      end
    end
    c_w_req  = 1'b0;
    c_w_bank = '0;
    c_w_addr = '0;
    c_w_data = '0;
    for (int unsigned g = 0; g < OutCols; g++) begin
      c_wx_req[g]  = 1'b0;
      c_wx_bank[g] = '0;
      c_wx_addr[g] = '0;
      c_wx_data[g] = '0;
    end

    axi_req_d = '0;
    axi_req_d.b_ready  = 1'b0;
    axi_req_d.r_ready  = 1'b0;
    axi_req_d.ar_valid = 1'b0;
    axi_req_d.aw_valid = 1'b0;
    axi_req_d.w_valid  = 1'b0;
    axi_req_d.ar.id    = IdWidth'(2);
    axi_req_d.ar.len   = '0;
    axi_req_d.ar.size  = axi_pkg::size_t'($clog2(DataWidth / 8));
    axi_req_d.ar.burst = axi_pkg::BURST_INCR;
    axi_req_d.ar.cache = axi_pkg::CACHE_MODIFIABLE;
    axi_req_d.aw.id    = IdWidth'(2);
    axi_req_d.aw.len   = '0;
    axi_req_d.aw.size  = axi_pkg::size_t'(2);  // default 4B; pair path uses 8B
    axi_req_d.aw.burst = axi_pkg::BURST_INCR;
    axi_req_d.aw.cache = '0;
    axi_req_d.w.last   = 1'b1;
    axi_req_d.w.strb   = '0;

    state_d     = state_q;
    for (int unsigned g = 0; g < OutCols; g++) begin
      acc_d[g]    = acc_q[g];
      sum_d[g]    = '0;
      sum_cv_d[g] = 1'b0;
    end
    // F0b-2: pipeline defaults (and empty-pipe on state entry).
    sum_v_d     = 1'b0;
    sum_first_d = 1'b0;
    sum_last_d  = 1'b0;
    sum_i_d     = '0;
    sum_j_d     = '0;
    // Dot-product issue metadata defaults (used only when DotPipeFloat is set).
    dot_start       = 1'b0;
    dot_first_issue = 1'b0;
    dot_last_issue  = 1'b0;
    dot_i_issue     = '0;
    dot_j_issue     = '0;
    // acc_d keeps the current accumulator unless a drain overrides it.
    err_d       = err_q;
    ar_inflight_d = ar_inflight_q;
    aw_sent_d   = aw_sent_q;
    w_sent_d    = w_sent_q;
    ar_i_en     = 1'b0;
    ar_t_en     = 1'b0;
    ar_j_en     = 1'b0;
    ar_i_d      = ar_i_q;
    ar_t_d      = ar_t_q;
    ar_j_d      = ar_j_q;

    ar_lane_push    = '0;
    ar_lane_push_en = 1'b0;
    ar_lane_pop_en  = 1'b0;
    ar_slot_we         = 1'b0;
    ar_slot_widx       = '0;
    ar_slot_push_row   = '0;
    ar_slot_push_col   = '0;
    ar_slot_r_en       = 1'b0;
    ar_slot_r_last     = 1'b0;
    ar_slot_ridx       = '0;
    ar_slot_ntake      = '0;
    la_n_d          = 8'd0;
    lb_n_d          = 8'd0;
    burst_first_d   = burst_first_q;
    c_pair_hold_d   = c_pair_hold_q;
    c_lo_we_d       = 1'b0;
    stc_w_left_d    = stc_w_left_q;
    stc_elem_d      = stc_elem_q;
    // Default is the FULL open-AW element count: one B response retires the
    // whole multi-beat burst, so the cursor advance must match what the AW
    // covered rather than a single element.
    stc_n_d         = stc_elem_q;  // default: retire full open AW on B
    stc_i_en        = 1'b0;
    stc_j_en        = 1'b0;
    stc_i_d         = stc_i_q;
    stc_j_d         = stc_j_q;
    lc_ar_fire      = 1'b0;
    lc_r_fire       = 1'b0;
    lc_w_fire       = 1'b0;
    lc_ar_beats     = 8'd0;

    unique case (state_q)
      ST_IDLE: begin
        ar_inflight_d = '0;
        aw_sent_d     = 1'b0;
        w_sent_d      = 1'b0;
        burst_first_d = 1'b0;
        c_pair_hold_d = 1'b0;
        stc_w_left_d  = 8'd0;
        stc_elem_d    = 8'd0;
        if (start_i) begin
          err_d   = 1'b0;
          state_d = (ReuseAEn || ReuseBEn) ? ST_PREP : ST_CHK;
        end
      end

      ST_PREP: if (span_valid) state_d = ST_CHK;

      ST_CHK: begin
        // AI-X9: B is k-major, so ldb must hold a row of k elements (was n).
        // A/B must be aligned to the element. Even n stores 8-byte C pairs;
        // odd n stores 4-byte C words.
        if (m_q == 0 || n_q == 0 || k_q == 0
            || m_q > LimM || n_q > LimN || !cap_ok_c
            || ai_fmt_bytes() > MaxElementBytes
            || lda_q < k_q[15:0] || ldb_q < k_q[15:0]
            || !g6lc_ai_island_cfg_pkg::ai_elem_aligned(pa_q, numfmt_q)
            || !g6lc_ai_island_cfg_pkg::ai_elem_aligned(pb_q, numfmt_q)
            || !g6lc_ai_island_cfg_pkg::ai_c_aligned(pc_q, n_q[0])) begin
          err_d   = 1'b1;
          state_d = ST_DONE;
        end else begin
          ar_inflight_d = '0;
          burst_first_d = 1'b0;
          ar_i_en = 1'b1; ar_i_d = '0;
          ar_t_en = 1'b1; ar_t_d = '0;
          ar_j_en = 1'b1; ar_j_d = '0;
          state_d       = ST_LA;
          // A resident: skip its load.  If B is resident too there is nothing
          // left to fetch, so go straight to the MAC with a cleared
          // accumulator, which is what ST_LB's exit would otherwise do.
          if (ReuseAEn && reuse_a_skip_q && reuse_a_safe && !reuse_a_invalidate_i) begin
            if (ReuseBEn && reuse_b_skip_q && reuse_b_safe && !reuse_b_invalidate_i) begin
              state_d = ST_MAC;
              for (int unsigned g = 0; g < OutCols; g++) acc_d[g] = '0;
            end else
              state_d = ST_LB;
          end
        end
      end

      // Load A: multi-beat INCR + multi-outstanding AR (issue runs ahead of R)
      ST_LA: begin
        begin
          automatic logic       ar_push, r_fire, r_match;
          automatic logic [7:0] nb;
          automatic logic [31:0] elems;
          automatic logic [ARSlotW-1:0] free_s, match_s;
          ar_push = 1'b0;
          r_fire  = 1'b0;
          r_match = 1'b0;
          free_s  = '0;
          match_s = '0;
          if (SplitArId) begin
            automatic logic found_free;
            found_free = 1'b0;
            for (int unsigned s = 0; s < MaxAROut; s++) begin
              if (!ar_slot_q[s].valid && !found_free) begin
                found_free = 1'b1;
                free_s = ARSlotW'(s);
              end
              if (ar_slot_q[s].valid &&
                  axi_resp_s.r.id == (ArIdBase + IdWidth'(s))) begin
                r_match = 1'b1;
                match_s = ARSlotW'(s);
              end
            end
          end
          // ---- Issue AR (may run concurrent with R) ----
          if (ar_hold_q) free_s = ar_hold_slot_q;
          if ((ar_hold_q || ar_inflight_q < ar_max_eff) && ar_i_q < m_q) begin
            axi_req_d.ar.addr  = ar_a_pre_addr;
            nb                 = ar_a_pre_nb;
            axi_req_d.ar.len   = axi_pkg::len_t'(nb - 8'd1);
            if (SplitArId)
              axi_req_d.ar.id = ArIdBase + IdWidth'(free_s);
            axi_req_d.ar_valid = 1'b1;
            if (axi_resp_s.ar_ready) begin
              ar_push         = 1'b1;
              ar_lane_push_en = 1'b1;
              ar_lane_push    = ar_a_pre_lane;
              ar_slot_we       = SplitArId;
              ar_slot_widx     = free_s;
              ar_slot_push_row = ar_i_q;
              ar_slot_push_col = ar_t_q;
              elems = ar_a_pre_elems;
              if (ar_a_pre_row_last) begin
                ar_t_en = 1'b1; ar_t_d = '0;
                ar_i_en = 1'b1; ar_i_d = ar_i_q + 32'd1;
              end else begin
                ar_t_en = 1'b1; ar_t_d = ar_t_q + elems;
              end
            end
          end
          // ---- Receive R ----
          axi_req_d.r_ready = (ar_inflight_q != '0) &&
                              (!SplitArId || !axi_resp_s.r_valid || r_match);
          if (ar_inflight_q != '0 && axi_resp_s.r_valid &&
              (!SplitArId || r_match)) begin
            automatic logic [BeatLaneW-1:0] lane0;
            automatic logic [31:0] n_take, rem_k, rem_beat, recv_i, recv_t;
            automatic logic recv_first;
            r_fire   = 1'b1;
            recv_i   = SplitArId ? ar_slot_q[match_s].row : i_q;
            recv_t   = SplitArId ? ar_slot_q[match_s].col : t_q;
            recv_first = SplitArId ? ar_slot_q[match_s].first : burst_first_q;
            lane0    = recv_first
                     ? (SplitArId ? ar_slot_q[match_s].lane0 : ar_head_lane)
                     : BeatLaneW'(0);
            rem_k    = k_bytes - recv_t;
            rem_beat = 32'(BytesPerBeat) - 32'(lane0);
            n_take   = rem_k;
            if (n_take > rem_beat) n_take = rem_beat;
            if (n_take > PeLanes)  n_take = PeLanes;
            la_n_d = n_take[7:0];
            ar_slot_r_en   = SplitArId;
            ar_slot_ridx   = match_s;
            ar_slot_r_last = axi_resp_s.r.last;
            ar_slot_ntake  = n_take;
            for (int unsigned p = 0; p < PeLanes; p++) begin
              if (32'(p) < n_take) begin
                automatic logic [31:0] tt;
                tt = recv_t + 32'(p);
                a_w_req [t_bank(tt)] = 1'b1;
                a_w_addr[t_bank(tt)] = a_bank_addr(recv_i, tt);
                a_w_data[t_bank(tt)] = byte_from_beat(
                    axi_resp_s.r.data, BeatLaneW'(unsigned'(lane0) + p));
              end
            end
            if (axi_resp_s.r.last)
              ar_lane_pop_en = 1'b1;
            if (!SplitArId && (t_q + n_take >= k_bytes) && (i_q + 1 == m_q)) begin
              ar_t_en = 1'b1; ar_t_d = '0;
              ar_j_en = 1'b1; ar_j_d = '0;
              ar_i_en = 1'b1; ar_i_d = '0;
              state_d = ST_LB;
            end else
              state_d = ST_LA;
          end
          // Net inflight + burst_first (handles AR+R same cycle)
          unique case ({ar_push, r_fire && axi_resp_s.r.last})
            2'b10: begin
              ar_inflight_d = ar_inflight_q + AROutW'(1);
              if (ar_inflight_q == '0) burst_first_d = 1'b1;
            end
            2'b01: begin
              ar_inflight_d = ar_inflight_q - AROutW'(1);
              burst_first_d = (ar_inflight_q > AROutW'(1));
            end
            2'b11: begin
              ar_inflight_d = ar_inflight_q;  // pop+push
              burst_first_d = 1'b1;           // new head (pushed or shifted)
            end
            default: ;
          endcase
          if (r_fire && !axi_resp_s.r.last)
            burst_first_d = 1'b0;
          if (SplitArId) begin
            if ((ar_i_en ? ar_i_d : ar_i_q) >= m_q && ar_inflight_d == '0)
              state_d = ST_LB;
          end else if (state_d == ST_LB)
            ar_inflight_d = '0;
          if (state_d == ST_LB && ReuseBEn && reuse_b_skip_q && reuse_b_safe &&
              !reuse_b_invalidate_i && !err_q &&
              !(axi_resp_s.r_valid && axi_req_d.r_ready && axi_resp_s.r.resp[1])) begin
            state_d = ST_MAC;
            for (int unsigned g = 0; g < OutCols; g++) acc_d[g] = '0;
            ar_inflight_d = '0;
            ar_i_en = 1'b1; ar_i_d = '0;
            ar_j_en = 1'b1; ar_j_d = '0;
            ar_t_en = 1'b1; ar_t_d = '0;
          end
        end
      end

      // Load B: k-major (AI-X9), so this is ST_LA with the row index swapped --
      // the burst runs along t (contiguous) and the row cursor is j.
      //
      // The oct-drain that used to live here is DELETED. When B was row-major
      // the burst ran along j, so one 64-bit beat landed in ONE bank at up to 8
      // different local addresses; that is the only reason the B tile needed
      // NumPorts(8) and the only reason a held-beat path
      // (beat_q/beat_lane_q/beat_left_q) existed. Under k-major a beat spreads
      // across PeLanes DIFFERENT banks at one address each -- exactly what A
      // already sustains with a single write port -- so the 8 ports and the
      // whole leftover path were buying nothing. Byte traffic is unchanged:
      // k bursts of row_bytes(n) becomes n bursts of row_bytes(k).
      ST_LB: begin
        begin
          automatic logic       ar_push, r_fire, r_match;
          automatic logic [7:0] nb;
          automatic logic [31:0] elems;
          automatic logic [ARSlotW-1:0] free_s, match_s;
          ar_push = 1'b0;
          r_fire  = 1'b0;
          r_match = 1'b0;
          free_s  = '0;
          match_s = '0;
          if (SplitArId) begin
            automatic logic found_free;
            found_free = 1'b0;
            for (int unsigned s = 0; s < MaxAROut; s++) begin
              if (!ar_slot_q[s].valid && !found_free) begin
                found_free = 1'b1;
                free_s = ARSlotW'(s);
              end
              if (ar_slot_q[s].valid &&
                  axi_resp_s.r.id == (ArIdBase + IdWidth'(s))) begin
                r_match = 1'b1;
                match_s = ARSlotW'(s);
              end
            end
          end
          // ---- Issue AR (may run concurrent with R) ----
          if (ar_hold_q) free_s = ar_hold_slot_q;
          if ((ar_hold_q || ar_inflight_q < ar_max_eff) && ar_j_q < n_q) begin
            axi_req_d.ar.addr  = ar_b_pre_addr;
            nb                 = ar_b_pre_nb;
            axi_req_d.ar.len   = axi_pkg::len_t'(nb - 8'd1);
            if (SplitArId)
              axi_req_d.ar.id = ArIdBase + IdWidth'(free_s);
            axi_req_d.ar_valid = 1'b1;
            if (axi_resp_s.ar_ready) begin
              ar_push         = 1'b1;
              ar_lane_push_en = 1'b1;
              ar_lane_push    = ar_b_pre_lane;
              ar_slot_we       = SplitArId;
              ar_slot_widx     = free_s;
              ar_slot_push_row = ar_j_q;
              ar_slot_push_col = ar_t_q;
              elems = ar_b_pre_elems;
              if (ar_b_pre_row_last) begin
                ar_t_en = 1'b1; ar_t_d = '0;
                ar_j_en = 1'b1; ar_j_d = ar_j_q + 32'd1;
              end else begin
                ar_t_en = 1'b1; ar_t_d = ar_t_q + elems;
              end
            end
          end
          // ---- Receive R ----
          axi_req_d.r_ready = (ar_inflight_q != '0) &&
                              (!SplitArId || !axi_resp_s.r_valid || r_match);
          if (ar_inflight_q != '0 && axi_resp_s.r_valid &&
              (!SplitArId || r_match)) begin
            automatic logic [BeatLaneW-1:0] lane0;
            automatic logic [31:0] n_take, rem_k, rem_beat, recv_j, recv_t;
            automatic logic recv_first;
            r_fire   = 1'b1;
            recv_j   = SplitArId ? ar_slot_q[match_s].row : j_q;
            recv_t   = SplitArId ? ar_slot_q[match_s].col : t_q;
            recv_first = SplitArId ? ar_slot_q[match_s].first : burst_first_q;
            lane0    = recv_first
                     ? (SplitArId ? ar_slot_q[match_s].lane0 : ar_head_lane)
                     : BeatLaneW'(0);
            rem_k    = k_bytes - recv_t;
            rem_beat = 32'(BytesPerBeat) - 32'(lane0);
            n_take   = rem_k;
            if (n_take > rem_beat) n_take = rem_beat;
            if (n_take > PeLanes)  n_take = PeLanes;
            lb_n_d = n_take[7:0];
            ar_slot_r_en   = SplitArId;
            ar_slot_ridx   = match_s;
            ar_slot_r_last = axi_resp_s.r.last;
            ar_slot_ntake  = n_take;
            for (int unsigned p = 0; p < PeLanes; p++) begin
              if (32'(p) < n_take) begin
                automatic logic [31:0] tt;
                tt = recv_t + 32'(p);
                for (int unsigned gg = 0; gg < OutCols; gg++)
                  if (col_grp(recv_j) == ColW'(gg)) begin
                    b_w_req [gg][t_bank(tt)] = 1'b1;
                    b_w_addr[gg][t_bank(tt)] = b_bank_addr(tt, recv_j);
                    b_w_data[gg][t_bank(tt)] = byte_from_beat(
                        axi_resp_s.r.data, BeatLaneW'(unsigned'(lane0) + p));
                  end
              end
            end
            if (axi_resp_s.r.last)
              ar_lane_pop_en = 1'b1;
            if (!SplitArId && (t_q + n_take >= k_bytes) && (j_q + 1 == n_q)) begin
              state_d = ST_MAC;
              for (int unsigned g = 0; g < OutCols; g++) acc_d[g] = '0;
            end else
              state_d = ST_LB;
          end
          // Net inflight + burst_first (handles AR+R same cycle)
          unique case ({ar_push, r_fire && axi_resp_s.r.last})
            2'b10: begin
              ar_inflight_d = ar_inflight_q + AROutW'(1);
              if (ar_inflight_q == '0) burst_first_d = 1'b1;
            end
            2'b01: begin
              ar_inflight_d = ar_inflight_q - AROutW'(1);
              burst_first_d = (ar_inflight_q > AROutW'(1));
            end
            2'b11: begin
              ar_inflight_d = ar_inflight_q;  // pop+push
              burst_first_d = 1'b1;           // new head (pushed or shifted)
            end
            default: ;
          endcase
          if (r_fire && !axi_resp_s.r.last)
            burst_first_d = 1'b0;
          if (SplitArId) begin
            if ((ar_j_en ? ar_j_d : ar_j_q) >= n_q && ar_inflight_d == '0) begin
              state_d = ST_MAC;
              for (int unsigned g = 0; g < OutCols; g++) acc_d[g] = '0;
            end
          end else if (state_d == ST_MAC)
            ar_inflight_d = '0;
        end
      end

      // Parallel MAC: lanes cover t_q .. t_q+PeLanes-1
      // Trail-store: when DualCRead and stc_i < i_q, stream completed rows on
      // free AXI (MAC does not use AXI). i_q==m means MAC finished all rows.
      //
      // F0b-2: the PE is one stage ahead of the accumulator. In each cycle:
      //   * issue operands from (i_q,j_q,t_q) and capture pe_sum as sum_d;
      //   * drain the previous cycle's sum_q into acc_q and, if it was the
      //     last step of (sum_i_q,sum_j_q), write the tile C at that address.
      //   * index (i,j,t) advance at issue rate.
      //
      // Throughput is preserved: operands issue every cycle. Only the C write
      // and accumulator update are delayed by one cycle. The drain uses the
      // captured (sum_i_q,sum_j_q) because (i_q,j_q) have already advanced.
      ST_MAC: begin
        begin
          automatic logic mac_active;
          automatic logic can_trail;
          automatic logic        can_pair;
          automatic logic [31:0] pairs_rem, nbeats, beats_done, j_eff;
          automatic logic [31:0] t_next;
          automatic logic        last_step;
          mac_active = (i_q < m_q);
          t_next     = t_q + mac_step;
          last_step  = (t_next >= k_q);
          // Trail-store only when no float dot is in flight: a pending result
          // still has to write its C bank, and that write must not race an AXI
          // read of the same bank from the store side.
          can_trail  = DualCRead && (DataWidth >= 64) && !acc_mode_q &&
                       (dot_pending_q == '0) && trail_ready;

          // ---- drain the previous issue -----------------------------------
          // The previous cycle's sum is now stable; add it to the accumulator
          // and write the tile if that issue completed an element.
          //
          // This is intentionally OUTSIDE the `mac_active` guard, so the last
          // in-flight sum drains even when the issue cursor has already
          // reached i_q == m and no new operands are being fed.
          if (sum_v_q) begin
            for (int unsigned g = 0; g < OutCols; g++) begin
              if (sum_cv_q[g]) begin
                acc_d[g] = mac_acc_next[g];
                if (sum_last_q) begin
                  if (g == 0) begin
                    c_w_req  = 1'b1;
                    c_w_bank = c_bank(sum_j_q);
                    c_w_addr = c_bank_addr(sum_i_q, sum_j_q);
                    c_w_data = mac_acc_next[0];
                  end else begin
                    c_wx_req[g]  = 1'b1;
                    c_wx_bank[g] = c_bank(sum_j_q + 32'(g));
                    c_wx_addr[g] = c_bank_addr(sum_i_q, sum_j_q + 32'(g));
                    c_wx_data[g] = mac_acc_next[g];
                  end
                end
              end
            end
          end

          // ---- issue the next step ----------------------------------------
          if (mac_active) begin
            // Tag the pipelined dot product when this is a float tile.
            dot_start      = mac_active && dot_pipe_en;
            dot_first_issue= (t_q == 0);
            dot_last_issue = last_step;
            dot_i_issue    = i_q;
            dot_j_issue    = j_q;

            // Capture what the PE produced this cycle. (i,j,t) are the issue
            // coordinates; they advance in the index logic below.
            if (DotPipeFloat && pe_float_en) begin
              // Dot output is captured directly in the main always_ff below;
              // these always_comb values are not used for the pipelined path.
              for (int unsigned g = 0; g < OutCols; g++) sum_d[g] = '0;
              sum_v_d    = 1'b0;
              sum_first_d= 1'b0;
              sum_last_d = 1'b0;
              sum_i_d    = '0;
              sum_j_d    = '0;
            end else begin
              for (int unsigned g = 0; g < OutCols; g++) begin
                sum_d[g]    = pe_sum[g];
                sum_cv_d[g] = col_v[g];
              end
              sum_v_d    = 1'b1;
              sum_first_d= (t_q == 0);
              sum_last_d = last_step;
              sum_i_d    = i_q;
              sum_j_d    = j_q;
            end
          end

          // Trail C-store (same pair path as ST_STC, cursor stc_i/stc_j)
          if (can_trail) begin
            // AI-X8: pair on EVEN n only, decided per ROW rather than per
            // position, so a row never transitions pair -> single midway.
            //
            // The old predicate was `!stc_j_q[0] && (stc_j_q + 1 < n_q)`, which
            // for odd n stores ceil(n/2)-1 pairs and then one single, i.e. TWO
            // AW transactions for one row. That transition is the AI-X8 defect:
            // m=2/n=3 returned a wrong C[0][2] with ST_OK and a correct ticket.
            // Bisected on one unchanged netlist:
            //   n=1     (single path only)          PASS
            //   n=4/n=6 (pair path only)            PASS
            //   m=1 n=3 (transition, no trailing)   PASS
            //   m=2 n=3 (transition, trailing)      FAIL
            // So neither path is wrong alone, and ST_STC's identical transition
            // is fine; only the trail store racing an active MAC breaks. The
            // race itself is NOT root-caused -- this removes the construct
            // rather than explaining it, which is why the fixtures stay.
            //
            // Cost: an odd-n C row now takes n beats instead of ceil(n/2).
            // C store is overlapped with MAC and is not the bottleneck, and odd
            // n is the rare shape, so this is the cheap side of the trade.
            can_pair = !n_q[0];
            if (can_pair) begin
              if (!aw_sent_q) begin
                pairs_rem = (n_q - stc_j_q) >> wsh_q;
                nbeats    = pairs_rem;
                // Inside the row still being computed only the beats whose C words
                // are already written may be burst; the AW length is fixed at issue.
                if (!(stc_i_q < 32'(c_rows_done_q)) && nbeats > ((c_cols_done_q - stc_j_q) >> wsh_q))
                  nbeats = (c_cols_done_q - stc_j_q) >> wsh_q;
                if (nbeats > MaxBurstBeats) nbeats = MaxBurstBeats;
                nbeats    = wide_c_q ? cap_nbeats_to_stripe(c_store_addr, nbeats)
                                     : cap_c_nbeats(c_store_addr, nbeats);
                if (nbeats == 0) nbeats = 1;
                axi_req_d.aw.addr  = c_store_addr;
                axi_req_d.aw.len   = axi_pkg::len_t'(nbeats - 32'd1);
                axi_req_d.aw.size  = axi_pkg::size_t'(32'd2 + 32'(wsh_q));
                axi_req_d.aw_valid = 1'b1;
                if (axi_resp_s.aw_ready) begin
                  aw_sent_d     = 1'b1;
                  stc_w_left_d  = nbeats[8:0];
                  stc_elem_d    = nbeats[15:0] << wsh_q;
                  w_sent_d      = 1'b0;
                  c_pair_hold_d = 1'b0;
                end
              end else if (stc_w_left_q != 9'd0) begin
                beats_done = 32'(stc_elem_q >> wsh_q) - 32'(stc_w_left_q);
                j_eff      = stc_j_q + (beats_done << wsh_q);
                begin
                  automatic wbeat_t wb;
                  wb = wbeat_words(32'(c_store_addr) + (beats_done << (32'd2 + 32'(wsh_q))),
                                   wide_c_q ? StoreWordsMax : 2);
                  axi_req_d.w.data = wb.data;
                  axi_req_d.w.strb = wb.strb;
                end
                axi_req_d.w.last  = (stc_w_left_q == 9'd1);
                axi_req_d.w_valid = 1'b1;
                if (axi_resp_s.w_ready) begin
                  stc_w_left_d = stc_w_left_q - 9'd1;
                  if (stc_w_left_q == 9'd1)
                    w_sent_d = 1'b1;
                end
              end else begin
                axi_req_d.b_ready = 1'b1;
                stc_n_d = stc_elem_q;
                if (axi_resp_s.b_valid) begin
                  if (axi_resp_s.b.resp inside {axi_pkg::RESP_DECERR,
                                                axi_pkg::RESP_SLVERR})
                    err_d = 1'b1;
                  aw_sent_d     = 1'b0;
                  w_sent_d      = 1'b0;
                  c_pair_hold_d = 1'b0;
                  stc_elem_d    = '0;
                  // advance store cursor
                  if (stc_j_q + 32'(stc_elem_q) >= n_q) begin
                    stc_j_en = 1'b1;
                    stc_j_d  = '0;
                    stc_i_en = 1'b1;
                    stc_i_d  = stc_i_q + 32'd1;
                  end else begin
                    stc_j_en = 1'b1;
                    stc_j_d  = stc_j_q + 32'(stc_elem_q);
                  end
                end
              end
            end else begin
              // Single i32 (odd n tail)
              axi_req_d.aw.addr = c_store_addr;
              axi_req_d.aw.size = axi_pkg::size_t'(2);
              begin
                automatic wbeat_t wb;
                wb = wbeat_at(64'(c_r0_data), 4, 32'(c_store_addr));
                axi_req_d.w.data = wb.data;
                axi_req_d.w.strb = wb.strb;
              end
              stc_n_d = 16'd1;
              if (!aw_sent_q) begin
                axi_req_d.aw_valid = 1'b1;
                if (axi_resp_s.aw_ready) begin
                  aw_sent_d  = 1'b1;
                  stc_elem_d = 16'd1;
                end
              end
              if (!w_sent_q) begin
                axi_req_d.w_valid = 1'b1;
                if (axi_resp_s.w_ready) w_sent_d = 1'b1;
              end
              axi_req_d.b_ready = 1'b1;
              if (aw_sent_q && w_sent_q && axi_resp_s.b_valid) begin
                if (axi_resp_s.b.resp inside {axi_pkg::RESP_DECERR,
                                              axi_pkg::RESP_SLVERR})
                  err_d = 1'b1;
                aw_sent_d     = 1'b0;
                w_sent_d      = 1'b0;
                c_pair_hold_d = 1'b0;
                stc_elem_d    = '0;
                if (stc_j_q + 1 >= n_q) begin
                  stc_j_en = 1'b1;
                  stc_j_d  = '0;
                  stc_i_en = 1'b1;
                  stc_i_d  = stc_i_q + 32'd1;
                end else begin
                  stc_j_en = 1'b1;
                  stc_j_d  = stc_j_q + 32'd1;
                end
              end
            end
          end

          // Exit: MAC done (i>=m) and store done (stc_i>=m). The pipeline
          // must be empty before leaving: a valid in-flight sum has its C
          // write one cycle later and cannot be cancelled.
          if (i_q >= m_q && stc_i_q >= m_q && !aw_sent_q && !sum_v_q &&
              dot_pending_q == '0)
            state_d = ST_DONE;
          else if (i_q >= m_q && stc_i_q >= m_q && aw_sent_q &&
                   dot_pending_q == '0)
            state_d = ST_MAC;  // finish open AW/B
          else if ((!DualCRead || acc_mode_q) && i_q >= m_q && dot_pending_q == '0) begin
            // PeLanes==1 (or accumulate mode, whose seed reads own port r0 during
            // the MAC): fall back to dedicated ST_STC
            state_d       = ST_STC;
            aw_sent_d     = 1'b0;
            w_sent_d      = 1'b0;
            c_pair_hold_d = 1'b0;
            stc_w_left_d  = '0;
            stc_elem_d    = '0;
          end else
            state_d = ST_MAC;
        end
      end

      // Accumulate: stream the existing C tile (contiguous, ldc = n) into the C
      // banks. One outstanding burst; each received beat is drained one 32-bit
      // word per cycle through the single C write port (R is held meanwhile).
      ST_LC: begin
        begin
          automatic logic [AddrWidth-1:0] lc_addr;
          automatic logic [31:0] beats_left;
          automatic logic [7:0]  nb;
          lc_addr    = beat_align(pc_q) + AddrWidth'(lc_issued_q) * AddrWidth'(BytesPerBeat);
          beats_left = lc_beats_q - lc_issued_q;
          nb         = (beats_left > MaxBurstBeats) ? 8'(MaxBurstBeats) : beats_left[7:0];
          nb         = cap_beats_to_stripe(lc_addr, nb);
          if (!lc_ar_busy_q && lc_issued_q < lc_beats_q) begin
            axi_req_d.ar.addr  = lc_addr;
            axi_req_d.ar.len   = axi_pkg::len_t'(nb - 8'd1);
            axi_req_d.ar_valid = 1'b1;
            lc_ar_beats        = nb;
            if (axi_resp_s.ar_ready) lc_ar_fire = 1'b1;
          end
          axi_req_d.r_ready = lc_ar_busy_q && !lc_buf_v_q;
          if (lc_ar_busy_q && !lc_buf_v_q && axi_resp_s.r_valid) begin
            lc_r_fire = 1'b1;
            if (axi_resp_s.r.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR})
              err_d = 1'b1;
          end
          if (lc_buf_v_q && lc_e_q < lc_total_q) begin
            c_w_req   = 1'b1;
            c_w_bank  = c_bank(lc_j_q);
            c_w_addr  = c_bank_addr(lc_i_q, lc_j_q);
            c_w_data  = lc_buf_q[32 * lc_word_q +: 32];
            lc_w_fire = 1'b1;
          end
          if (err_q) begin
            if (!lc_ar_busy_q) state_d = ST_DONE;
          end else if (lc_e_q >= lc_total_q && !lc_buf_v_q && !lc_ar_busy_q) begin
            state_d = ST_MAC;
            for (int unsigned g = 0; g < OutCols; g++) acc_d[g] = '0;
          end
        end
      end

      ST_STC: begin
        // Fallback single-lane / non-trail path (also used if trail disabled).
        // Multi-beat pair path (≥64-bit) on stc_i/stc_j cursor.
        begin
          automatic logic        can_pair;
          automatic logic [31:0] pairs_rem, nbeats, beats_done, j_eff;
          // AI-X8: even n only, per row -- see the trail-store copy in ST_MAC.
          // Kept identical to the trail predicate so the two store sites cannot
          // disagree about how a row is chunked.
          can_pair = (DataWidth >= 64) && !n_q[0];

          if (can_pair) begin
            if (!aw_sent_q) begin
              pairs_rem = (n_q - stc_j_q) >> wsh_q;
              nbeats    = pairs_rem;
              if (nbeats > MaxBurstBeats) nbeats = MaxBurstBeats;
              nbeats    = wide_c_q ? cap_nbeats_to_stripe(c_store_addr, nbeats)
                                   : cap_c_nbeats(c_store_addr, nbeats);
              if (nbeats == 0) nbeats = 1;
              axi_req_d.aw.addr  = c_store_addr;
              axi_req_d.aw.len   = axi_pkg::len_t'(nbeats - 32'd1);
              axi_req_d.aw.size  = axi_pkg::size_t'(32'd2 + 32'(wsh_q));
              axi_req_d.aw_valid = 1'b1;
              if (axi_resp_s.aw_ready) begin
                aw_sent_d     = 1'b1;
                stc_w_left_d  = nbeats[8:0];
                stc_elem_d    = nbeats[15:0] << wsh_q;
                w_sent_d      = 1'b0;
                c_pair_hold_d = 1'b0;
              end
            end else if (stc_w_left_q != 9'd0) begin
              beats_done = 32'(stc_elem_q >> wsh_q) - 32'(stc_w_left_q);
              j_eff      = stc_j_q + (beats_done << wsh_q);
              if (DualCRead) begin
                begin
                  automatic wbeat_t wb;
                  wb = wbeat_words(32'(c_store_addr) + (beats_done << (32'd2 + 32'(wsh_q))),
                                   wide_c_q ? StoreWordsMax : 2);
                  axi_req_d.w.data = wb.data;
                  axi_req_d.w.strb = wb.strb;
                end
                axi_req_d.w.last  = (stc_w_left_q == 9'd1);
                axi_req_d.w_valid = 1'b1;
                if (axi_resp_s.w_ready) begin
                  stc_w_left_d = stc_w_left_q - 9'd1;
                  if (stc_w_left_q == 9'd1)
                    w_sent_d = 1'b1;
                end
              end else if (!c_pair_hold_q) begin
                c_lo_we_d     = 1'b1;
                c_pair_hold_d = 1'b1;
              end else begin
                begin
                  automatic wbeat_t wb;
                  wb = wbeat_at({c_r0_data, c_lo_q}, 8,
                                32'(c_store_addr) + (beats_done << 3));
                  axi_req_d.w.data = wb.data;
                  axi_req_d.w.strb = wb.strb;
                end
                axi_req_d.w.last  = (stc_w_left_q == 9'd1);
                axi_req_d.w_valid = 1'b1;
                if (axi_resp_s.w_ready) begin
                  stc_w_left_d  = stc_w_left_q - 9'd1;
                  c_pair_hold_d = 1'b0;
                  if (stc_w_left_q == 9'd1)
                    w_sent_d = 1'b1;
                end
              end
            end else begin
              axi_req_d.b_ready = 1'b1;
              stc_n_d = stc_elem_q;
              if (axi_resp_s.b_valid) begin
                if (axi_resp_s.b.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR})
                  err_d = 1'b1;
                aw_sent_d     = 1'b0;
                w_sent_d      = 1'b0;
                c_pair_hold_d = 1'b0;
                stc_elem_d    = '0;
                if (stc_j_q + 32'(stc_elem_q) >= n_q) begin
                  stc_j_en = 1'b1;
                  stc_j_d  = '0;
                  stc_i_en = 1'b1;
                  stc_i_d  = stc_i_q + 32'd1;
                  if (stc_i_q + 1 >= m_q)
                    state_d = ST_DONE;
                  else
                    state_d = ST_STC;
                end else begin
                  stc_j_en = 1'b1;
                  stc_j_d  = stc_j_q + 32'(stc_elem_q);
                  state_d  = ST_STC;
                end
              end
            end
          end else begin
            axi_req_d.aw.addr = c_store_addr;
            axi_req_d.aw.size = axi_pkg::size_t'(2);
            begin
              automatic wbeat_t wb;
              wb = wbeat_at(64'(c_r0_data), 4, 32'(c_store_addr));
              axi_req_d.w.data = wb.data;
              axi_req_d.w.strb = wb.strb;
            end
            stc_n_d = 16'd1;
            if (!aw_sent_q) begin
              axi_req_d.aw_valid = 1'b1;
              if (axi_resp_s.aw_ready) begin
                aw_sent_d  = 1'b1;
                stc_elem_d = 16'd1;
              end
            end
            if (!w_sent_q) begin
              axi_req_d.w_valid = 1'b1;
              if (axi_resp_s.w_ready) w_sent_d = 1'b1;
            end
            axi_req_d.b_ready = 1'b1;
            if (aw_sent_q && w_sent_q && axi_resp_s.b_valid) begin
              if (axi_resp_s.b.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR})
                err_d = 1'b1;
              aw_sent_d     = 1'b0;
              w_sent_d      = 1'b0;
              c_pair_hold_d = 1'b0;
              stc_elem_d    = '0;
              if (stc_j_q + 1 >= n_q) begin
                stc_j_en = 1'b1;
                stc_j_d  = '0;
                stc_i_en = 1'b1;
                stc_i_d  = stc_i_q + 32'd1;
                if (stc_i_q + 1 >= m_q)
                  state_d = ST_DONE;
                else
                  state_d = ST_STC;
              end else begin
                stc_j_en = 1'b1;
                stc_j_d  = stc_j_q + 32'd1;
                state_d  = ST_STC;
              end
            end
          end
        end
      end

      ST_DONE: state_d = ST_IDLE;
      default: state_d = ST_IDLE;
    endcase
    // Accumulate mode enters the MAC through ST_LC so the tile holds C first.
    if (acc_mode_q && state_d == ST_MAC && state_q != ST_MAC && state_q != ST_LC)
      state_d = lc_mul_ready_q ? ST_LC : state_q;  // hold until the seed product is ready

  end
`endif

  // 8-branch `jk_fan[0..7]` fanout tree + `m_m0_q`, `n_m0_q`, `n_m1_q`, `k_m0_q`, `k_m1_q`, `sp_q0..2`
  // companions (eliminates 62-load `job_kick_ev` broadcast at L5063/L5092/L5156!)
  wire job_kick_ev = (state_m0_q == ST_IDLE) && start_i;
  wire job_run_ev  = (state_m3_q != ST_IDLE) && (state_m3_q != ST_DONE);
  for (genvar jf = 0; jf < 8; jf++) begin : gen_jk_fan
    if (jf < 2)      assign jk_fan[jf] = (state_m0_q == ST_IDLE) && start_i;
    else if (jf < 4) assign jk_fan[jf] = (state_m1_q == ST_IDLE) && start_i;
    else if (jf < 6) assign jk_fan[jf] = (state_m2_q == ST_IDLE) && start_i;
    else             assign jk_fan[jf] = (state_m3_q == ST_IDLE) && start_i;
  end

  // Evaluate `n_i` / `m_i` / `numfmt_i` expressions DIRECTLY inside `always_ff @(posedge clk_i)`
  // (avoids Verilator 5.008 `AI-X4` comb-wire sensitivity miss when TB drives unpacked port arrays!),
  // and latch `stride_a_q` / `stride_b_q` / `stride_b_grp_q` in `ST_CHK` from registered `numfmt_q`/`lda_q`/`ldb_q`!
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_sp_companions
    if (!rst_ni) begin
      sp_q0 <= 1'b0; sp_q1 <= 1'b0; sp_q2 <= 1'b0;
      acc_m0_q <= 1'b0; acc_m1_q <= 1'b0;
    end else if (jk_fan[0]) begin
      sp_q0 <= (DataWidth >= 64) && !n_i[0];
      sp_q1 <= (DataWidth >= 64) && !n_i[0];
      sp_q2 <= (DataWidth >= 64) && !n_i[0];
      acc_m0_q <= accumulate_i; acc_m1_q <= accumulate_i;
    end
  end
  for (genvar gg = 0; gg < OutCols; gg++) begin : gen_n_minus_g
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_nmg_all
      if (!rst_ni) begin
        n_minus_g_q[gg]   <= '0;
        n_minus_grd_q[gg] <= '0;
      end else if (jk_fan[1]) begin
        n_minus_g_q[gg]   <= (n_i > 32'(gg)) ? (n_i - 32'(gg)) : 32'd0;
        n_minus_grd_q[gg] <= (n_i > 32'(gg)) ? (n_i - 32'(gg)) : 32'd0;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_mnk_mirrors_all
    if (!rst_ni) begin
      m_m0_q <= '0; m_m1_q <= '0;
      n_m0_q <= '0; n_m1_q <= '0;
      k_m0_q <= '0; k_m1_q <= '0;
    end else if (jk_fan[1]) begin
      m_m0_q <= m_i; m_m1_q <= (m_i == 32'd0) ? 32'd0 : (m_i - 32'd1);
      n_m0_q <= n_i; n_m1_q <= n_i;
      k_m0_q <= k_i; k_m1_q <= k_i;
    end
  end

  // Replace `axi_req_d.*` internal reads with scalar `rd_r_ready_s` & `st_w_valid_s`
  // + split `p_stc_ctrl` into 1-field `always_ff`s + narrow 7-bit `ntake` borrow in `gen_ar_slot_s`!
  wire la_r_err = !SplitArId && (state_m3_q == ST_LA) && (ar_inflight_q != '0) && axi_resp_s.r_valid &&
                  (axi_resp_s.r.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR});
  wire lb_r_err = !SplitArId && (state_m3_q == ST_LB) && (ar_inflight_q != '0) && axi_resp_s.r_valid &&
                  (axi_resp_s.r.resp inside {axi_pkg::RESP_DECERR, axi_pkg::RESP_SLVERR});
  wire sp_r_err =  SplitArId && axi_resp_s.r_valid && rd_r_ready_s && axi_resp_s.r.resp[1];

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_gemm_state
    if (!rst_ni) begin
      state_q <= ST_IDLE;
      done_q  <= 1'b0;
    end else begin
      state_q <= state_d;
      done_q  <= (state_m3_q == ST_DONE);
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_gemm_err
    if (!rst_ni)                                err_q <= 1'b0;
    else if ((state_m3_q == ST_IDLE) && start_i) err_q <= 1'b0;
    else if (la_r_err || lb_r_err || sp_r_err ||
             ((state_m3_q == ST_CHK) && bad_job) ||
             (store_b_fire && axi_resp_s.b.resp[1]) ||
             (lc_r_fire    && axi_resp_s.r.resp[1])) err_q <= 1'b1;
  end

  // 2. Per-column byte-sliced `acc_q[0..1][g]` & `sum_q[g]` + `sum_cv_q[g]`
  for (genvar g = 0; g < OutCols; g++) begin : gen_acc_sum_col
    for (genvar b = 0; b < 4; b++) begin : gen_b
      logic dp_b, dv_b;
      assign dp_b = dot_pipe_en;
      assign dv_b = dot_valid;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ac_b
        if (!rst_ni) begin
          acc_q[0][g][b*8 +: 8] <= '0;
          acc_q[1][g][b*8 +: 8] <= '0;
          sum_q[g][b*8 +: 8]    <= '0;
        end else begin
          acc_q[0][g][b*8 +: 8] <= acc_d[0][g][b*8 +: 8];
          acc_q[1][g][b*8 +: 8] <= acc_d[1][g][b*8 +: 8];
          sum_q[g][b*8 +: 8]    <= dp_b ? (dv_b ? dot_sum[g][b*8 +: 8] : 8'd0) : sum_d[g][b*8 +: 8];
        end
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_scv
      if (!rst_ni) sum_cv_q[g] <= 1'b0;
      else         sum_cv_q[g] <= dot_pipe_en ? (dot_valid && dot_cv_out[g]) : sum_cv_d[g];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_sum_meta
    if (!rst_ni) begin
      sum_v_q <= 1'b0; sum_first_q <= 1'b0; sum_last_q <= 1'b0; sum_ph_q <= 1'b0;
      sum_i_q <= '0; sum_j_q <= '0;
    end else if (dot_pipe_en) begin
      sum_v_q     <= dot_valid;
      sum_first_q <= dot_valid && dot_first_out;
      sum_last_q  <= dot_valid && dot_last_out;
      sum_ph_q    <= dot_valid && dot_ph_out;
      sum_i_q     <= dot_valid ? dot_i_out : '0;
      sum_j_q     <= dot_valid ? dot_j_out : '0;
    end else begin
      sum_v_q     <= sum_v_d;
      sum_first_q <= sum_first_d;
      sum_last_q  <= sum_last_d;
      sum_ph_q    <= sum_ph_d;
      sum_i_q     <= sum_i_d;
      sum_j_q     <= sum_j_d;
    end
  end

  // 3. ST_CHK pitch & wide-C config
  wire chk_wide_ok = WideCStore && !n_q[0] &&
                     ((n_q     & 32'(StoreWordsMax - 1)) == 32'd0) &&
                     ((ldc_eff & 32'(StoreWordsMax - 1)) == 32'd0) &&
                     ((pc_q    & AddrWidth'(BytesPerBeat - 1)) == '0);
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_chk_cfg
    if (!rst_ni) begin
      pitch_sh_q <= '0; wide_c_q <= 1'b0; wsh_q <= StoreShW'(1);
    end else if (state_q == ST_CHK) begin
      pitch_sh_q <= pitch_sh_c;
      wide_c_q   <= chk_wide_ok;
      wsh_q      <= chk_wide_ok ? StoreShW'(StoreShMax) : StoreShW'(1);
    end
  end

  // 4. Write-once job descriptor parameters (`m_q`, `n_q`, `k_q`, `pa_q`, `pb_q`, `pc_q`, `stride_*_q`)
  //    Compute `stride_*_q` in `ST_CHK` from registered `(numfmt_q, lda_q, ldb_q, acc_m0_q)` (<8 FO4 regtoreg
  //    AND 100% immune to Verilator 5.008 `AI-X4` comb-wire sensitivity on unpacked `numfmt_v[i]` ports!)
  wire fq_i4 = (numfmt_q == 3'd1);
  wire fq_2b = (numfmt_q == 3'd5) || (numfmt_q == 3'd6);
  wire fq_4b = (numfmt_q == 3'd7);
  wire fq_1b = !fq_i4 && !fq_2b && !fq_4b;
  wire [15:0] lda_q_i4  = {1'b0, lda_q[15:1]} + {15'd0, lda_q[0]};
  wire [15:0] ldb_q_i4  = {1'b0, ldb_q[15:1]} + {15'd0, ldb_q[0]};
  wire [31:0] str_a_chk = ({32{fq_i4}} & {16'd0, lda_q_i4})     |
                          ({32{fq_2b}} & {15'd0, lda_q, 1'b0})  |
                          ({32{fq_4b}} & {14'd0, lda_q, 2'b00}) |
                          ({32{fq_1b}} & {16'd0, lda_q});
  wire [31:0] str_b_chk = ({32{fq_i4}} & {16'd0, ldb_q_i4})     |
                          ({32{fq_2b}} & {15'd0, ldb_q, 1'b0})  |
                          ({32{fq_4b}} & {14'd0, ldb_q, 2'b00}) |
                          ({32{fq_1b}} & {16'd0, ldb_q});
  wire [31:0] str_bg_chk= acc_m0_q ? str_b_chk : (str_b_chk << ColShift);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_job_flags
    if (!rst_ni) begin
      lda_q <= '0; ldb_q <= '0; ldc_q <= '0;
      numfmt_q <= '0; pe_float_en_q <= 1'b0; dot_pipe_en_q <= DotPipeInt; acc_mode_q <= 1'b0;
    end else if (jk_fan[2]) begin
      lda_q <= lda_i; ldb_q <= ldb_i; ldc_q <= ldc_i;
      numfmt_q      <= numfmt_i;
      pe_float_en_q <= (numfmt_i inside {3'd3, 3'd4, 3'd5, 3'd6, 3'd7});
      dot_pipe_en_q <= (DotPipeFloat &&  (numfmt_i inside {3'd3, 3'd4, 3'd5, 3'd6, 3'd7})) ||
                       (DotPipeInt   && !(numfmt_i inside {3'd3, 3'd4, 3'd5, 3'd6, 3'd7}));
      acc_mode_q    <= accumulate_i;
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_job_mnk_b
    logic jk_b, ck_b;
    assign jk_b = jk_fan[2];
    assign ck_b = (state_m2_q == ST_CHK);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_jmnk
      if (!rst_ni) begin
        m_q[b*8 +: 8] <= '0; n_q[b*8 +: 8] <= '0; k_q[b*8 +: 8] <= '0;
      end else if (jk_b) begin
        m_q[b*8 +: 8] <= m_i[b*8 +: 8]; n_q[b*8 +: 8] <= n_i[b*8 +: 8]; k_q[b*8 +: 8] <= k_i[b*8 +: 8];
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_jstr
      if (!rst_ni) begin
        stride_a_q[b*8 +: 8] <= '0; stride_b_q[b*8 +: 8] <= '0; stride_b_grp_q[b*8 +: 8] <= '0;
      end else if (ck_b) begin
        stride_a_q[b*8 +: 8]     <= str_a_chk[b*8 +: 8];
        stride_b_q[b*8 +: 8]     <= str_b_chk[b*8 +: 8];
        stride_b_grp_q[b*8 +: 8] <= str_bg_chk[b*8 +: 8];
      end
    end
  end
  for (genvar bg = 0; bg < (AddrWidth + 7) / 8; bg++) begin : gen_job_ptr_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    logic jk_b;
    assign jk_b = jk_fan[3];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_jptr
      if (!rst_ni) begin
        pa_q[HI:LO] <= '0; pb_q[HI:LO] <= '0; pc_q[HI:LO] <= '0;
      end else if (jk_b) begin
        pa_q[HI:LO] <= ptr_a_i[HI:LO]; pb_q[HI:LO] <= ptr_b_i[HI:LO]; pc_q[HI:LO] <= ptr_c_i[HI:LO];
      end
    end
  end

  // 5. AR issue cursors & inflight
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_inflight
    if (!rst_ni) begin
      ar_inflight_q <= '0; burst_first_q <= 1'b0;
    end else if (jk_fan[4]) begin
      ar_inflight_q <= '0; burst_first_q <= 1'b0;
    end else begin
      ar_inflight_q <= ar_inflight_d;
      burst_first_q <= burst_first_d;
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_ar_ijt_b
    logic jk_b, ie_b, je_b, te_b;
    assign jk_b = jk_fan[4];
    assign ie_b = !jk_fan[4] && ar_i_en;
    assign je_b = !jk_fan[4] && ar_j_en;
    assign te_b = !jk_fan[4] && ar_t_en;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_arijt
      if (!rst_ni) begin
        ar_i_q[b*8 +: 8] <= '0; ar_j_q[b*8 +: 8] <= '0; ar_t_q[b*8 +: 8] <= '0;
      end else if (jk_b) begin
        ar_i_q[b*8 +: 8] <= '0; ar_j_q[b*8 +: 8] <= '0; ar_t_q[b*8 +: 8] <= '0;
      end else begin
        if (ie_b) ar_i_q[b*8 +: 8] <= ar_i_d[b*8 +: 8];
        if (je_b) ar_j_q[b*8 +: 8] <= ar_j_d[b*8 +: 8];
        if (te_b) ar_t_q[b*8 +: 8] <= ar_t_d[b*8 +: 8];
      end
    end
  end

  // 2-level fanout trees for `gen_ar_lane_fifo` and `gen_ar_slot_s` (using `jk_fan[5]` + 7-bit `receive_count_n`!)
  localparam int unsigned SL_GRP = (MaxAROut + 3) / 4;
  logic [SL_GRP-1:0] sl_jk_g, sl_we_g, sl_ren_g, sl_rlast_g, alm_push_g, alm_pop_g;
  for (genvar gg = 0; gg < SL_GRP; gg++) begin : gen_sl_fan_g
    assign sl_jk_g[gg]    = jk_fan[5];
    assign sl_we_g[gg]    = SplitArId && load_ar_offer && axi_resp_s.ar_ready;
    assign sl_ren_g[gg]   = SplitArId && la_act_q2 && (ar_inflight_q != '0) && axi_resp_s.r_valid && load_r_match;
    assign sl_rlast_g[gg] = axi_resp_s.r.last;
    assign alm_push_g[gg] = load_ar_offer && axi_resp_s.ar_ready;
    assign alm_pop_g[gg]  = la_act_q2 && (ar_inflight_q != '0) && axi_resp_s.r_valid && (!SplitArId || load_r_match) && axi_resp_s.r.last;
  end

  for (genvar gk = 0; gk < MaxAROut; gk++) begin : gen_ar_lane_fifo
    localparam int GG = gk / 4;
    wire both_ev      = alm_push_g[GG] && alm_pop_g[GG];
    wire push_at_both = both_ev && ((ar_inflight_q != '0) ? (ar_inflight_q == AROutW'(gk + 1)) : (gk == 0));
    wire push_only    = !alm_pop_g[GG] && alm_push_g[GG] && (ar_inflight_q == AROutW'(gk));
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_alm
      if (!rst_ni)                         ar_lane_mem_q[gk] <= '0;
      else if (push_at_both || push_only)  ar_lane_mem_q[gk] <= ar_lane_push;
      else if (alm_pop_g[GG] && (gk < MaxAROut - 1)) ar_lane_mem_q[gk] <= ar_lane_mem_q[gk + 1];
    end
  end

  wire [31:0] slot_push_rem_w = k_bytes - ar_slot_push_col;
  for (genvar gs = 0; gs < MaxAROut; gs++) begin : gen_ar_slot_s
    localparam int GG = gs / 4;
    if (!SplitArId) begin : gen_nosplit
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) ar_slot_q[gs] <= '0;
      end
    end else begin : gen_split
      wire s_we   = !sl_jk_g[GG] && sl_we_g[GG]  && (ar_slot_widx == ARSlotW'(gs));
      wire s_ren  = !sl_jk_g[GG] && sl_ren_g[GG] && (ar_slot_ridx == ARSlotW'(gs));
      // Stationary per-slot arithmetic: when `s_ren` fires (`receive_slot == gs`),
      // `receive_lane` and `receive_rem` ARE `ar_slot_q[gs]`'s own flops — ZERO `r.id -> rslot_sel_w`
      // mux inside `s_rem_sub` / `s_col_add` / `s_wrap` (`28.00 intoreg -> <=10 FO4 regtoreg`!)
      wire [BeatLaneW-1:0] gs_lane  = ar_slot_q[gs].first ? ar_slot_q[gs].lane0 : BeatLaneW'(0);
      wire [ReceiveCountW-1:0] gs_rm= ReceiveCountW'(32'(BytesPerBeat) - 32'(gs_lane));
      wire [ReceiveCountW-1:0] gs_lim= ((BytesPerBeat > PeLanes) && (gs_rm > ReceiveCountW'(PeLanes)))
                                     ? ReceiveCountW'(PeLanes) : gs_rm;
      wire [8:0]  sr_lo8    = {1'b0, ar_slot_q[gs].rem[7:0]} - {1'b0, 8'(gs_lim)};
      wire [23:0] sr_hi_m1  = ar_slot_q[gs].rem[31:8] - 24'd1;
      wire [31:0] s_rem_sub = {sr_lo8[8] ? sr_hi_m1 : ar_slot_q[gs].rem[31:8], sr_lo8[7:0]};
      wire        s_rem_hi_z= (ar_slot_q[gs].rem[31:16] == 16'd0) && (ar_slot_q[gs].rem[15:8] == 8'd0);
      wire        s_wrap    = s_rem_hi_z && (ar_slot_q[gs].rem[7:0] <= 8'(gs_lim));
      wire [8:0]  sc_lo8    = {1'b0, ar_slot_q[gs].col[7:0]} + {1'b0, 8'(gs_lim)};
      wire [23:0] sc_hi_p1  = ar_slot_q[gs].col[31:8] + 24'd1;
      wire [31:0] s_col_add = {sc_lo8[8] ? sc_hi_p1 : ar_slot_q[gs].col[31:8], sc_lo8[7:0]};
      wire [31:0] s_row_p1  = ar_slot_q[gs].row + 32'd1;

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl_meta
        if (!rst_ni) begin
          ar_slot_q[gs].valid <= 1'b0;
          ar_slot_q[gs].first <= 1'b0;
          ar_slot_q[gs].lane0 <= '0;
        end else if (sl_jk_g[GG]) begin
          ar_slot_q[gs].valid <= 1'b0;
          ar_slot_q[gs].first <= 1'b0;
          ar_slot_q[gs].lane0 <= '0;
        end else if (s_we) begin
          ar_slot_q[gs].valid <= 1'b1;
          ar_slot_q[gs].first <= 1'b1;
          ar_slot_q[gs].lane0 <= ar_lane_push;
        end else if (s_ren) begin
          if (sl_rlast_g[GG]) ar_slot_q[gs].valid <= 1'b0;
          else                ar_slot_q[gs].first <= 1'b0;
        end
      end

      wire s_radv = s_ren && !sl_rlast_g[GG];
      // Standard `if (!rst_ni) ... else if (jk_b)` async-reset form (<13.5 FO4 vs 28.50 at L5112!)
      for (genvar b = 0; b < 4; b++) begin : gen_sl_w32_b
        logic jk_b, we_b, ra_b, wr_b;
        assign jk_b = sl_jk_g[GG];
        assign we_b = s_we;
        assign ra_b = !s_we && s_radv;
        assign wr_b = s_wrap;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl_row_b
          if (!rst_ni)          ar_slot_q[gs].row[b*8 +: 8] <= '0;
          else if (jk_b)        ar_slot_q[gs].row[b*8 +: 8] <= '0;
          else if (we_b)        ar_slot_q[gs].row[b*8 +: 8] <= ar_slot_push_row[b*8 +: 8];
          else if (ra_b & wr_b) ar_slot_q[gs].row[b*8 +: 8] <= s_row_p1[b*8 +: 8];
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl_col_b
          if (!rst_ni)   ar_slot_q[gs].col[b*8 +: 8] <= '0;
          else if (jk_b) ar_slot_q[gs].col[b*8 +: 8] <= '0;
          else if (we_b) ar_slot_q[gs].col[b*8 +: 8] <= ar_slot_push_col[b*8 +: 8];
          else if (ra_b) ar_slot_q[gs].col[b*8 +: 8] <= wr_b ? 8'd0 : s_col_add[b*8 +: 8];
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_sl_rem_b
          if (!rst_ni)   ar_slot_q[gs].rem[b*8 +: 8] <= '0;
          else if (jk_b) ar_slot_q[gs].rem[b*8 +: 8] <= '0;
          else if (we_b) ar_slot_q[gs].rem[b*8 +: 8] <= slot_push_rem_w[b*8 +: 8];
          else if (ra_b) ar_slot_q[gs].rem[b*8 +: 8] <= wr_b ? k_bytes[b*8 +: 8] : s_rem_sub[b*8 +: 8];
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_stc_flags
    if (!rst_ni) begin
      aw_sent_q <= 1'b0; w_sent_q <= 1'b0; c_pair_hold_q <= 1'b0;
    end else begin
      aw_sent_q     <= aw_sent_d;
      w_sent_q      <= w_sent_d;
      c_pair_hold_q <= jk_fan[6] ? 1'b0 : c_pair_hold_d;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_stc_wleft
    if (!rst_ni)           stc_w_left_q <= '0;
    else if (jk_fan[6])    stc_w_left_q <= '0;
    else                   stc_w_left_q <= stc_w_left_d;
  end
  for (genvar hb = 0; hb < 2; hb++) begin : gen_stcelem_b
    logic jk_b;
    assign jk_b = jk_fan[6];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ste_b
      if (!rst_ni)   stc_elem_q[hb*8 +: 8] <= '0;
      else if (jk_b) stc_elem_q[hb*8 +: 8] <= '0;
      else           stc_elem_q[hb*8 +: 8] <= stc_elem_d[hb*8 +: 8];
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_dot_pend
    if (!rst_ni) dot_pending_q <= '0;
    else         dot_pending_q <= dot_pipe_en
                   ? (dot_pending_q + (dot_start ? 1'd1 : 1'd0) - ((dot_valid && (dot_pending_q != '0)) ? 1'd1 : 1'd0))
                   : '0;
  end

  for (genvar b = 0; b < 4; b++) begin : gen_stc_ij_b
    logic jk_b, cl_b, ie_b, je_b;
    assign jk_b = jk_fan[6];
    assign cl_b = c_lo_we_d;
    assign ie_b = stc_i_en;
    assign je_b = stc_j_en;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_clo_b
      if (!rst_ni)   c_lo_q[b*8 +: 8] <= '0;
      else if (cl_b) c_lo_q[b*8 +: 8] <= c_r_data[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_stij_b
      if (!rst_ni) begin
        stc_i_q[b*8 +: 8] <= '0; stc_j_q[b*8 +: 8] <= '0;
      end else begin
        if (ie_b)      stc_i_q[b*8 +: 8] <= stc_i_d[b*8 +: 8];
        else if (jk_b) stc_i_q[b*8 +: 8] <= '0;
        if (je_b)      stc_j_q[b*8 +: 8] <= stc_j_d[b*8 +: 8];
        else if (jk_b) stc_j_q[b*8 +: 8] <= '0;
      end
    end
  end

`ifdef G6LC_AI_GEMM_LEGACY_CONTROL
  wire        cred_we_ev   = !jk_fan[7] && (state_m3_q == ST_MAC) && c_w_req;
  wire [31:0] cred_j_src   = sum_j_q;
  wire [RowCountW-1:0] cred_row_in = RowCountW'(sum_i_q);
`else
  wire        cred_we_ev   = !jk_fan[7] && commit_v_q;
  wire [31:0] cred_j_src   = commit_j_q;
  wire [RowCountW-1:0] cred_row_in = RowCountW'(commit_i_q);
`endif
  wire [31:0] ce_cred      = acc_mode_q ? 32'd1 : 32'(OutCols);
  wire [16:0] cjp_lo       = {1'b0, cred_j_src[15:0]} + {1'b0, ce_cred[15:0]};
  wire [31:0] cred_j_plus  = {cjp_lo[16] ? (cred_j_src[31:16] + 16'd1) : cred_j_src[31:16], cjp_lo[15:0]};
  wire cjp_gt_hi = (cred_j_plus[31:16] >  n_m1_q[31:16]);
  wire cjp_eq_hi = (cred_j_plus[31:16] == n_m1_q[31:16]);
  wire cred_clamp_n  = cjp_gt_hi || (cjp_eq_hi && (cred_j_plus[15:0] >  n_m1_q[15:0]));
  wire cred_row_done = cred_we_ev && (cjp_gt_hi || (cjp_eq_hi && (cred_j_plus[15:0] >= n_m1_q[15:0])));

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_c_rows_done
    if (!rst_ni) begin
      c_rows_done_q <= '0;
      c_cols_row_q  <= '0;
    end else if (jk_fan[7]) begin
      c_rows_done_q <= '0;
      c_cols_row_q  <= '0;
    end else begin
      if (cred_row_done) c_rows_done_q <= cred_row_in + RowCountW'(1);
      if (cred_we_ev)    c_cols_row_q  <= cred_row_in;
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_ccols_done_b
    logic jk_b, cw_b, cn_b;
    assign jk_b = jk_fan[7];
    assign cw_b = cred_we_ev;
    assign cn_b = cred_clamp_n;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ccd_b
      if (!rst_ni)   c_cols_done_q[b*8 +: 8] <= '0;
      else if (jk_b) c_cols_done_q[b*8 +: 8] <= '0;
      else if (cw_b) c_cols_done_q[b*8 +: 8] <= cn_b ? n_m1_q[b*8 +: 8] : cred_j_plus[b*8 +: 8];
    end
  end

  // 8. PMU beat/cycle counters
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pmu_cy
    if (!rst_ni)           pmu_cy_q <= '0;
    else if (jk_fan[7])    pmu_cy_q <= '0;
    else if (job_run_ev)   pmu_cy_q <= pmu_cy_q + 32'd1;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pmu_r
    if (!rst_ni)                                                  pmu_r_q <= '0;
    else if (jk_fan[7])                                           pmu_r_q <= '0;
    else if (job_run_ev && rd_r_ready_s && axi_resp_s.r_valid)    pmu_r_q <= pmu_r_q + 32'd1;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_pmu_w
    if (!rst_ni)                                                  pmu_w_q <= '0;
    else if (jk_fan[7])                                           pmu_w_q <= '0;
    else if (job_run_ev && st_w_valid_s && axi_resp_s.w_ready)    pmu_w_q <= pmu_w_q + 32'd1;
  end

  // 9. MAC / non-SplitArId cursors:
  //   - `ijt_rst_*` computed directly from `load_complete_q` / `chk_ra_ok` (removes 34 loads from `state_d`!)
  //   - `ns_take_pure` computed off pure `!SplitArId` flops (removes `r_valid` / `la_n_d` from 32b/64b adders!)
  wire ijt_rst_chk = (state_m2_q == ST_CHK) && !bad_job && chk_ra_ok && (!skip_b || !acc_m0_q);
  wire ijt_rst_la  = (state_m2_q == ST_LA)  && load_complete_q && (!skip_b || !acc_m0_q);
  wire ijt_rst_lb  = (state_m2_q == ST_LB)  && load_complete_q && !acc_m0_q;

  wire [BeatLaneW-1:0] ns_cur_lane = burst_first_q ? ar_head_lane : BeatLaneW'(0);
  wire [ReceiveCountW-1:0] ns_cur_rm  = ReceiveCountW'(32'(BytesPerBeat) - 32'(ns_cur_lane));
  wire [ReceiveCountW-1:0] ns_cur_lim = ((BytesPerBeat > PeLanes) && (ns_cur_rm > ReceiveCountW'(PeLanes)))
                                      ? ReceiveCountW'(PeLanes) : ns_cur_rm;
  wire ns_cur_fits = (recv_rem_q[31:16] == 16'd0) && (recv_rem_q[15:ReceiveCountW] == '0) &&
                     (recv_rem_q[ReceiveCountW-1:0] < ns_cur_lim);
  wire [7:0] ns_take_pure = 8'(ns_cur_fits ? recv_rem_q[ReceiveCountW-1:0] : ns_cur_lim);

  wire ns_la_step = !SplitArId && (state_m2_q == ST_LA) && (ar_inflight_q != '0) && axi_resp_s.r_valid;
  wire ns_lb_step = !SplitArId && (state_m2_q == ST_LB) && (ar_inflight_q != '0) && axi_resp_s.r_valid;
  wire ns_ab_eol  = (t_q + 32'(ns_take_pure)) >= k_bytes;
  wire ns_la_eol  = ns_ab_eol;
  wire ns_lb_eol  = ns_ab_eol;
  wire ns_la_more = (i_q < m_m1_q);
  wire ns_lb_more = ((j_q + 32'd1) != n_m0_q);
  wire mac_adv_ev = (state_m2_q == ST_MAC) && rows_left_q && ph_q;
  wire mac_k_end  = tms1_ge_k;
  wire mac_j_end  = jce_ge_n;

  // Split `i_q`, `j_q`, and `t_q` into 3 independent byte-sliced registers (<12.5 FO4 vs 31.87 at L5440!)
  wire ijt_clr_all = jk_fan[0] || ijt_rst_chk || ijt_rst_la || ijt_rst_lb;
  wire [31:0] jq_p1_w = j_q + 32'd1;
  wire [31:0] tq_ns_w = t_q + 32'(ns_take_pure);

  wire iq_clr  = ijt_clr_all || (ns_la_step && ns_la_eol && !ns_la_more) || (ns_lb_step && ns_lb_eol && !ns_lb_more);
  wire iq_inc  = !iq_clr && ((ns_la_step && ns_la_eol && ns_la_more) || (mac_adv_ev && mac_k_end && mac_j_end));

  wire jq_clr  = ijt_clr_all || (ns_la_step && ns_la_eol && !ns_la_more) ||
                 (ns_lb_step && ns_lb_eol && !ns_lb_more) || (mac_adv_ev && mac_k_end && mac_j_end);
  wire jq_inc1 = !jq_clr && (ns_lb_step && ns_lb_eol && ns_lb_more);
  wire jq_incc = !jq_clr && !jq_inc1 && (mac_adv_ev && mac_k_end && !mac_j_end);

  wire tq_clr  = ijt_clr_all || (ns_la_step && ns_la_eol) || (ns_lb_step && ns_lb_eol) || (mac_adv_ev && mac_k_end);
  wire tq_ns   = !tq_clr && ((ns_la_step && !ns_la_eol) || (ns_lb_step && !ns_lb_eol));
  wire tq_mac  = !tq_clr && !tq_ns && (mac_adv_ev && !mac_k_end);

  for (genvar b = 0; b < 4; b++) begin : gen_ijt_q_b
    logic ic_b, ii_b, jc_b, j1_b, j2_b, tc_b, tn_b, tm_b;
    assign ic_b = iq_clr;  assign ii_b = iq_inc;
    assign jc_b = jq_clr;  assign j1_b = jq_inc1; assign j2_b = jq_incc;
    assign tc_b = tq_clr;  assign tn_b = tq_ns;   assign tm_b = tq_mac;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_iq_b
      if (!rst_ni)   i_q[b*8 +: 8] <= '0;
      else if (ic_b) i_q[b*8 +: 8] <= '0;
      else if (ii_b) i_q[b*8 +: 8] <= ip1_w[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_jq_b
      if (!rst_ni)   j_q[b*8 +: 8] <= '0;
      else if (jc_b) j_q[b*8 +: 8] <= '0;
      else if (j1_b) j_q[b*8 +: 8] <= jq_p1_w[b*8 +: 8];
      else if (j2_b) j_q[b*8 +: 8] <= jce_w[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tq_b
      if (!rst_ni)   t_q[b*8 +: 8] <= '0;
      else if (tc_b) t_q[b*8 +: 8] <= '0;
      else if (tn_b) t_q[b*8 +: 8] <= tq_ns_w[b*8 +: 8];
      else if (tm_b) t_q[b*8 +: 8] <= tms1_w[b*8 +: 8];
    end
  end

`ifdef G6LC_MUT_AI_CURSOR_STRIDE
  wire [AddrWidth-1:0] a_rb_step_mac = a_row_base_q + AddrWidth'(1);
`else
  wire [AddrWidth-1:0] a_rb_step_mac = a_row_base_q + AddrWidth'(stride_a_q);
`endif
  wire [AddrWidth-1:0] a_rb_step_la  = a_row_base_q + AddrWidth'(stride_a_q);
  wire [AddrWidth-1:0] b_rb_step_lb  = b_row_base_q + AddrWidth'(stride_b_q);
  wire [AddrWidth-1:0] b_rb_step_mac = b_row_base_q + (AddrWidth'(stride_b_grp_q) << 1);
  wire [AddrWidth-1:0] a_cur_la_inc  = a_cur_q      + AddrWidth'(ns_take_pure);
  wire [AddrWidth-1:0] b_cur_lb_inc  = b_cur_q      + AddrWidth'(ns_take_pure);
  wire [AddrWidth-1:0] mac_step_bytes= AddrWidth'(fmt_row_bytes(mac_step));
  wire [AddrWidth-1:0] a_cur_mac_inc = a_cur_q      + mac_step_bytes;
  wire [AddrWidth-1:0] b_cur_mac_inc = b_cur_q      + mac_step_bytes;

  localparam int unsigned CUR_BGRP = (AddrWidth + 7) / 8;
  logic [CUR_BGRP-1:0] jk_cur_g, rlb_cur_g;
  for (genvar cg = 0; cg < CUR_BGRP; cg++) begin : gen_cur_fan
    assign jk_cur_g[cg]  = jk_fan[0];
    assign rlb_cur_g[cg] = ijt_rst_lb;
  end

  for (genvar bg = 0; bg < CUR_BGRP; bg++) begin : gen_ab_cur_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < AddrWidth) ? (LO + 7) : (AddrWidth - 1);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_acur_b
      if (!rst_ni) begin
        a_row_base_q[HI:LO] <= '0; a_cur_q[HI:LO] <= '0;
      end else if (jk_cur_g[bg]) begin
        a_row_base_q[HI:LO] <= ptr_a_i[HI:LO]; a_cur_q[HI:LO] <= ptr_a_i[HI:LO];
      end else if (rlb_cur_g[bg]) begin
        a_row_base_q[HI:LO] <= pa_q[HI:LO];    a_cur_q[HI:LO] <= pa_q[HI:LO];
      end else if (ns_la_step) begin
        if (ns_la_eol) begin
          a_row_base_q[HI:LO] <= ns_la_more ? a_rb_step_la[HI:LO] : pa_q[HI:LO];
          a_cur_q[HI:LO]      <= ns_la_more ? a_rb_step_la[HI:LO] : pa_q[HI:LO];
        end else a_cur_q[HI:LO] <= a_cur_la_inc[HI:LO];
      end else if (mac_adv_ev) begin
        if (mac_k_end) begin
          if (mac_j_end) begin
            a_row_base_q[HI:LO] <= a_rb_step_mac[HI:LO];
            a_cur_q[HI:LO]      <= a_rb_step_mac[HI:LO];
          end else a_cur_q[HI:LO] <= a_row_base_q[HI:LO];
        end else a_cur_q[HI:LO] <= a_cur_mac_inc[HI:LO];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_bcur_b
      if (!rst_ni) begin
        b_row_base_q[HI:LO] <= '0; b_cur_q[HI:LO] <= '0;
      end else if (jk_cur_g[bg]) begin
        b_row_base_q[HI:LO] <= ptr_b_i[HI:LO]; b_cur_q[HI:LO] <= ptr_b_i[HI:LO];
      end else if (rlb_cur_g[bg]) begin
        b_row_base_q[HI:LO] <= pb_q[HI:LO];    b_cur_q[HI:LO] <= pb_q[HI:LO];
      end else if (ns_lb_step) begin
        if (ns_lb_eol) begin
          b_row_base_q[HI:LO] <= ns_lb_more ? b_rb_step_lb[HI:LO] : pb_q[HI:LO];
          b_cur_q[HI:LO]      <= ns_lb_more ? b_rb_step_lb[HI:LO] : pb_q[HI:LO];
        end else b_cur_q[HI:LO] <= b_cur_lb_inc[HI:LO];
      end else if (mac_adv_ev) begin
        if (mac_k_end) begin
          b_row_base_q[HI:LO] <= mac_j_end ? pb_q[HI:LO] : b_rb_step_mac[HI:LO];
          b_cur_q[HI:LO]      <= mac_j_end ? pb_q[HI:LO] : b_rb_step_mac[HI:LO];
        end else b_cur_q[HI:LO] <= b_cur_mac_inc[HI:LO];
      end
    end
  end

  // D2b: the lc_total/lc_beats job product m*n is computed once at job
  // start by a 32-cycle shift-add accumulator (g6lc_ai_mul_seq) instead of
  // an atomic multiplier evaluated every cycle.
  logic        lc_mul_done, lc_mul_ready_q, lc_mul_started_q, lc_mul_start;
  logic [63:0] lc_mul_prod;
  // A pulse can complete during the A/B loads, long before ST_LC is reached.
  // Retain its completion for this descriptor. Launch once, only for a checked
  // accumulate job, so rejected/non-accumulate jobs cannot leave a stale multiply.
  assign lc_mul_start = state_q == ST_CHK && !bad_job && acc_mode_q && !lc_mul_started_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin lc_mul_ready_q <= 1'b0; lc_mul_started_q <= 1'b0; end
    else if (state_q == ST_IDLE && start_i) begin
      lc_mul_ready_q <= 1'b0; lc_mul_started_q <= 1'b0;
    end else begin
      if (lc_mul_start) lc_mul_started_q <= 1'b1;
      if (lc_mul_done) lc_mul_ready_q <= 1'b1;
    end
  end
  g6lc_ai_mul_seq #(.WA(32), .WB(32)) i_lc_mul (
    .clk_i, .rst_ni,
    .start_i   (lc_mul_start),
    .a_i       (m_q),
    .b_i       (n_q),
    .done_o    (lc_mul_done),
    .product_o (lc_mul_prod)
  );

  // ST_LC loader state. Idle outside ST_LC so entry always starts clean.
  // A136: pre-register n_q - 1 and lc_total - 1 before ST_LC entry so row/job
  // end compares run directly on flops without a 32-bit +1 adder in series.
  // Split `lc_buf_q` (`DataWidth` bits, byte-sliced!) & `lc_beats_q`/`lc_total_q` out of `ST_LC` FSM (<14 FO4!)
  logic [31:0] lc_n_m1_q, lc_total_m1_q;
  logic        lc_row_last, lc_elem_last;
  assign lc_row_last  = (lc_j_q >= lc_n_m1_q);
  assign lc_elem_last = (lc_e_q >= lc_total_m1_q);

  wire lc_idle_prep = (state_q != ST_LC);
  wire [31:0] lc_beats_init_w = (32'((pc_q >> 2) & AddrWidth'(WordsPerBeat - 1)) + lc_mul_prod[31:0]
                                 + 32'(WordsPerBeat - 1)) >> LcWordW;
  wire [31:0] lc_tot_m1_w = lc_mul_prod[31:0] - 32'd1;
  wire [31:0] lc_nm1_w    = n_q - 32'd1;

  // 2-level `8 x (DataWidth/64)` fanout tree on `lc_idle_prep` & `lc_r_fire` (<12 FO4 vs 49.30 at L3101!)
  localparam int unsigned LC_BYTES = DataWidth / 8;
  localparam int unsigned LC_BGRP  = (LC_BYTES + 7) / 8;
  logic [LC_BGRP-1:0] lc_ip_g, lc_rf_g;
  for (genvar gg = 0; gg < LC_BGRP; gg++) begin : gen_lcbuf_fan
    assign lc_ip_g[gg] = (state_q != ST_LC);
    assign lc_rf_g[gg] = (state_q == ST_LC) && lc_ar_busy_q && !lc_buf_v_q && axi_resp_s.r_valid;
  end
  for (genvar b = 0; b < LC_BYTES; b++) begin : gen_lcbuf_b
    localparam int GG = b / 8;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lb_b
      if (!rst_ni || lc_ip_g[GG]) lc_buf_q[b*8 +: 8] <= '0;
      else if (lc_rf_g[GG])       lc_buf_q[b*8 +: 8] <= axi_resp_s.r.data[b*8 +: 8];
    end
  end

  for (genvar b = 0; b < 4; b++) begin : gen_lc_prep_b
    logic ip_b;
    assign ip_b = lc_idle_prep;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lcp_b
      if (!rst_ni) begin
        lc_total_q[b*8 +: 8] <= '0; lc_total_m1_q[b*8 +: 8] <= '0;
        lc_n_m1_q[b*8 +: 8]  <= '0; lc_beats_q[b*8 +: 8]    <= '0;
      end else if (ip_b) begin
        lc_total_q[b*8 +: 8]    <= lc_mul_prod[b*8 +: 8];
        lc_total_m1_q[b*8 +: 8] <= lc_tot_m1_w[b*8 +: 8];
        lc_n_m1_q[b*8 +: 8]     <= lc_nm1_w[b*8 +: 8];
        lc_beats_q[b*8 +: 8]    <= lc_beats_init_w[b*8 +: 8];
      end
    end
  end

  // Split `p_lc_loader_fsm` into 3 narrow independent process owners (<12.5 FO4!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lc_ar_side
    if (!rst_ni || lc_idle_prep) begin
      lc_issued_q <= '0; lc_burst_left_q <= '0; lc_ar_busy_q <= 1'b0;
    end else begin
      if (lc_ar_fire) begin
        lc_ar_busy_q    <= 1'b1;
        lc_burst_left_q <= lc_ar_beats;
        lc_issued_q     <= lc_issued_q + 32'(lc_ar_beats);
      end
      if (lc_r_fire) begin
        lc_burst_left_q <= lc_burst_left_q - 8'd1;
        if ((lc_burst_left_q == 8'd1) || axi_resp_s.r.last) lc_ar_busy_q <= 1'b0;
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lc_rx_side
    if (!rst_ni || lc_idle_prep) begin
      lc_recv_q <= '0; lc_buf_v_q <= 1'b0; lc_word_q <= '0;
    end else begin
      if (lc_r_fire) begin
        lc_buf_v_q <= 1'b1;
        lc_word_q  <= (lc_recv_q == 32'd0) ? LcWordW'((pc_q >> 2) & AddrWidth'(WordsPerBeat - 1)) : '0;
        lc_recv_q  <= lc_recv_q + 32'd1;
      end else if (lc_w_fire) begin
        if ((lc_word_q == LcWordW'(WordsPerBeat - 1)) || lc_elem_last)
          lc_buf_v_q <= 1'b0;
        else
          lc_word_q  <= lc_word_q + LcWordW'(1);
      end else if (lc_buf_v_q && (lc_e_q >= lc_total_q)) begin
        lc_buf_v_q <= 1'b0;
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_lc_wr_side
    if (!rst_ni || lc_idle_prep) begin
      lc_e_q <= '0; lc_i_q <= '0; lc_j_q <= '0;
    end else if (lc_w_fire) begin
      lc_e_q <= lc_e_q + 32'd1;
      if (lc_row_last) begin lc_j_q <= '0; lc_i_q <= lc_i_q + 32'd1; end
      else                   lc_j_q <= lc_j_q + 32'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // Layer contracts (L3 of the feedback-latency ladder): fire on the cycle of the
  // violation in every simulation -- backend bench, island gates, SoC suite --
  // instead of surfacing as a wrong C word or a stray AXI beat downstream. Each
  // rule is the run-time face of a property proven over the pure functions in
  // corev_apu/ai_island/formal/g6lc_ai_gemm_flat_props.sv. Simulation only.
  // ---------------------------------------------------------------------------
  // pragma translate_off
  always_ff @(posedge clk_i) if (rst_ni) begin
    // C1  Operand bank writes/reads stay inside the panel banks.
    for (int unsigned p = 0; p < PeLanes; p++) begin
      if (a_w_req[p]) assert (32'(a_w_addr[p]) < OperandWordsA)
        else $error("g6lc_ai_gemm_seq C1: A bank write %0d beyond OperandWordsA %0d", a_w_addr[p], OperandWordsA);
      for (int unsigned g = 0; g < OutCols; g++)
        if (b_w_req[g][p]) assert (32'(b_w_addr[g][p]) < OperandWordsBGrp)
          else $error("g6lc_ai_gemm_seq C1: B bank write %0d beyond OperandWordsBGrp %0d", b_w_addr[g][p], OperandWordsBGrp);
      if (a_r_req[p] && state_q == ST_MAC) assert (32'(a_r_addr[p]) < OperandWordsA)
        else $error("g6lc_ai_gemm_seq C1: A bank read %0d beyond OperandWordsA", a_r_addr[p]);
      for (int unsigned g = 0; g < OutCols; g++)
        if (b_r_req[g][p] && state_q == ST_MAC) assert (32'(b_r_addr[g][p]) < OperandWordsBGrp)
          else $error("g6lc_ai_gemm_seq C1: B bank read %0d beyond OperandWordsBGrp", b_r_addr[g][p]);
    end
    // C2  C bank writes stay inside the result bank.
    if (c_w_req) assert (32'(c_w_addr) < BankWords)
      else $error("g6lc_ai_gemm_seq C2: C bank write %0d beyond BankWords %0d", c_w_addr, BankWords);
    // C3  No AXI burst crosses a DRAM channel stripe (N>1 only; N=1 is one channel).
    if (NrChannels > 1 && axi_req_d.ar_valid)
      assert (g6lc_ai_island_cfg_pkg::dram_burst_fits_stripe(NrChannels, ChanShift, 64'(axi_req_d.ar.addr),
                                                   (32'(axi_req_d.ar.len) + 32'd1) << axi_req_d.ar.size))
        else $error("g6lc_ai_gemm_seq C3: AR burst at %h len %0d crosses the %0d B stripe",
                    axi_req_d.ar.addr, axi_req_d.ar.len, 1 << ChanShift);
    if (NrChannels > 1 && axi_req_d.aw_valid)
      assert (g6lc_ai_island_cfg_pkg::dram_burst_fits_stripe(NrChannels, ChanShift, 64'(axi_req_d.aw.addr),
                                                   (32'(axi_req_d.aw.len) + 32'd1) << axi_req_d.aw.size))
        else $error("g6lc_ai_gemm_seq C3: AW burst at %h len %0d crosses the %0d B stripe",
                    axi_req_d.aw.addr, axi_req_d.aw.len, 1 << ChanShift);
    // C4  The trail store never reads a C pair the MAC has not written yet (intra-row
    //     trailing is bounded by the written-column count).
    if (state_q == ST_MAC && c_r0_req && !acc_mode_q && !(stc_i_q < 32'(c_rows_done_q)))
      assert (32'(c_cols_row_q) == stc_i_q && 32'(c_r0_addr) <= c_bank_addr(stc_i_q, c_cols_done_q - 32'd1))
        else $error("g6lc_ai_gemm_seq C4: trail store reads C row %0d word %0d beyond %0d written columns",
                    stc_i_q, c_r0_addr, c_cols_done_q);
  end
  // pragma translate_on

  // pragma translate_off
  // r7 R1: ready_o stays combinational (desc_engine same-cycle start
  // coupling); every start must land while the sequencer is idle.
  assert property (@(posedge clk_i) disable iff (!rst_ni)
      start_i |-> ready_o);

  // pragma translate_off
  // D4 equivalence: barrel-shift wbeat forms vs the loop references,
  // addr swept by a free-running counter so every byte lane / word-fit
  // combination is exercised (incl. the drop-at-edge corner cases).
  int unsigned g6lc_ai_wbeat_eq;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) g6lc_ai_wbeat_eq <= 0;
    else begin
      g6lc_ai_wbeat_eq <= g6lc_ai_wbeat_eq + 1;
      assert (wbeat_words(32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0],
                          wide_c_q ? StoreWordsMax : 2)
              == wbeat_words_ref(32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0],
                                 wide_c_q ? StoreWordsMax : 2))
        else $error("g6lc_ai_gemm_seq: wbeat_eq words mismatch");
      assert (wbeat_at({c_r0_data, c_lo_q}, 8,
                       32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0])
              == wbeat_at_ref({c_r0_data, c_lo_q}, 8,
                              32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0]))
        else $error("g6lc_ai_gemm_seq: wbeat_eq at8 mismatch");
      assert (wbeat_at(64'(c_r0_data), 4,
                       32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0])
              == wbeat_at_ref(64'(c_r0_data), 4,
                              32'(c_store_addr) + g6lc_ai_wbeat_eq[5:0]))
        else $error("g6lc_ai_gemm_seq: wbeat_eq at4 mismatch");
    end
  end
  final $display("[equiv] g6lc_ai_gemm_seq wbeat_eq: checked=%0d", g6lc_ai_wbeat_eq);

  // D2a equivalence at the owning phase: load t is bytes; MAC t is elements.
  // The other panel's cursor is intentionally idle while A or B loads.
  int unsigned g6lc_ai_acur_eq, g6lc_ai_bcur_eq;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin g6lc_ai_acur_eq <= 0; g6lc_ai_bcur_eq <= 0; end
    else begin
      if ((!SplitArId && state_q == ST_LA) || (state_q == ST_MAC && i_q < m_q)) begin
        g6lc_ai_acur_eq <= g6lc_ai_acur_eq + 1;
        assert (a_cur_q == a_addr(pa_q, i_q, state_q == ST_MAC ? fmt_row_bytes(t_q) : t_q, lda_q))
          else $error("g6lc_ai_gemm_seq: acur_eq mismatch");
      end
      if ((!SplitArId && state_q == ST_LB) || (state_q == ST_MAC && i_q < m_q)) begin
        g6lc_ai_bcur_eq <= g6lc_ai_bcur_eq + 1;
        assert (b_cur_q == b_addr(pb_q, state_q == ST_MAC ? fmt_row_bytes(t_q) : t_q, j_q, ldb_q))
          else $error("g6lc_ai_gemm_seq: bcur_eq mismatch");
      end
    end
  end
  final $display("[equiv] g6lc_ai_gemm_seq acur_eq: checked=%0d", g6lc_ai_acur_eq);
  final $display("[equiv] g6lc_ai_gemm_seq bcur_eq: checked=%0d", g6lc_ai_bcur_eq);

  // pragma translate_on
endmodule
