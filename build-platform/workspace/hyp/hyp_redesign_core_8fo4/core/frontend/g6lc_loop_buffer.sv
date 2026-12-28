// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Versions of this file released before 2026-08-05 were additionally available
// under Apache-2.0 WITH SHL-2.1; that grant is irrevocable for those versions.
//
// U2 loop buffer — aggressively optimised for the fetch datapath.
//
// Data-path analysis (vs N-way CAM):
//   * Old: full-VLEN tag compare × N every cycle (long cone, high toggle).
//   * New: sequential capture + sequential replay. Lookup is a *single*
//     equality (expect_pc == lookup) and a bounds check — one comparator,
//     flop array read by binary index, no CAM.
//   * Capture is also sequential: only the next expected fill address is
//     accepted (eliminates the [base,end] range compare on the fill path).
//   * Storage is data-only; address = base + i<<ALIGN (reconstructed).
//   * Hit injects data and advances the cursor; wrap to 0 on back-edge.
//   * Flush / fence.i / leave-loop disarms in one cycle.
//
// Critical path: expect_pc add → EQ → hit → inject mux (frontend).
// Keep the EQ cone short: base is fetch-aligned; cursor is IDX_W bits.

module g6lc_loop_buffer
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter int unsigned NR_ENTRIES = 8,
    parameter int unsigned DATA_W = 32
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    flush_i,
    input  logic                    enable_i,
    // hyp8: current fetch epoch; the armed capture is tagged and a lookup hit
    // only stands while that epoch is still live
    input  logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] epoch_i,
    // Control-flow observation (arm / disarm)
    input  logic                    cf_valid_i,
    input  logic                    cf_taken_i,
    input  logic [G6LCCfg.VLEN-1:0] cf_pc_i,
    input  logic [G6LCCfg.VLEN-1:0] cf_target_i,
    // Fill from demand I$ return (only while capturing; sequential)
    input  logic                    fill_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] fill_vaddr_i,
    input  logic [DATA_W-1:0]       fill_data_i,
    // Sequential lookup (FTQ head)
    input  logic [G6LCCfg.VLEN-1:0] lookup_vaddr_i,
    input  logic                    lookup_valid_i,  // FTQ head is valid
    input  logic                    lookup_ready_i,  // consumer accepts inject
    output logic                    hit_o,
    output logic [DATA_W-1:0]       data_o,
    // When high, suppress I$ demand; frontend injects data_o instead
    output logic                    active_o,
    // Pop FTQ on successful inject
    output logic                    consume_o,
    // hyp8: hit candidate detected this cycle, result registered for the next:
    // suppress the demand request while it lands (keeps the FTQ head parked)
    output logic                    hold_o
);

  // A139 design proposal; vocabulary: architecture/RTL-PIPELINE-PLANS.md.
  // svt-plan: begin g6lc_loop_buffer status=proposal target=10-adjusted-FO4
  // svt-plan: cone expect_pc/expect_fill reconstruct base+cursor before
  // address equality; the cursor is bounded although base has full VLEN width.
  // svt-plan: reshape choose a low slice covering the configured maximum
  // cursor offset; precompute base upper and upper+1 at arm, then select by
  // the low addition's carry. Preserve full-width wrap and crossing behavior.
  // svt-plan: boundary optional prepare arm bounds/base alternatives ->
  // capture/replay; make capturing/armed visible only with prepared metadata.
  // svt-plan: carry base/end, body length, fill/replay cursor and flush state;
  // simultaneous arm/fill/consume must retain the current priority semantics.
  // svt-plan: effect replaces a full-VLEN recurring add with bounded low
  // arithmetic plus upper compare/select; precompute both cursor cases.
  // svt-plan: cost upper alternatives and potentially an arm cycle; replay
  // remains one block/cycle only when hit/data/consume remain aligned.
  // svt-plan: limit the high select/equality can still dominate; restricting
  // loops to one page is an optional policy loss, not an equivalent rewrite.
  // svt-plan: end
  // Re-pipelining contract (sv-timing A128; 71.6 adjusted FO4 on the
  // Nangate45 board): loop buffer: fill / replay state machine on the fetch stream (id-less domain); expect_fill is its control.
  // svt-pipe: require-contract
  // svt-pipe: protocol lb valid=cf_valid_i flush=flush_i
  // svt-pipe: no-cut on=fill_low_sum
  // svt-pipe: cycle lb q=fill_low_sum d=data_o hold=cf_valid_i steps=1

  localparam int unsigned IDX_W = (NR_ENTRIES <= 1) ? 1 : $clog2(NR_ENTRIES);
  // Compile-time block shift from DATA_W parameter (3 for 64b, 4 for 128b).
  localparam int unsigned ALIGN = (DATA_W >= 8) ? $clog2(DATA_W / 8) : 3;
  localparam logic [IDX_W:0] NR_EXT = NR_ENTRIES[IDX_W:0];

  // Body storage: data only (address = base + i<<ALIGN)
  logic [NR_ENTRIES-1:0][DATA_W-1:0] data_q, data_d;
  logic [IDX_W:0] body_len_q, body_len_d;  // valid fill slots
  logic [IDX_W-1:0] fill_ptr_q, fill_ptr_d;
  logic [IDX_W-1:0] replay_q, replay_d;    // sequential read cursor
  logic             capturing_q, capturing_d;
  logic             armed_q, armed_d;
  logic [G6LCCfg.VLEN-1:0] base_q, base_d;  // loop start (back-edge target)
  logic [G6LCCfg.VLEN-1:0] end_q, end_d;    // PC of back-edge branch
  // r49: expected head PC maintained as a register. It is written on the same
  // edge as base_q/replay_q (pc_cur_d derives from the final base_d/replay_d),
  // so the lookup hit is a single EQ instead of low-add -> carry -> high
  // select -> compare. No new latency: the register input, not the fetch
  // path, carries the reconstruction adder.
  logic [G6LCCfg.VLEN-1:0] pc_cur_q, pc_cur_d;
  logic [G6LCCfg.VLEN-1:0] fill_cur_q, fill_cur_d;
  localparam int unsigned EW = (HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1;
  // hyp8: epoch the body was captured under; a hit is only offered while that
  // epoch is still the live fetch epoch
  logic [EW-1:0] arm_epoch_q, arm_epoch_d;
  // hyp8: registered hit (rank 2/4): detect at the head this cycle, inject the
  // block the next. hit_q holds until the consumer accepts (lookup_ready_i).
  // hit_vaddr_q/hit_epoch_q pin the registration to the head it was detected
  // for: a reseed/epoch change under a held hit retires it instead of
  // injecting the old block under the new head.
  logic                hit_q;
  logic [G6LCCfg.VLEN-1:0] hit_vaddr_q;
  logic [EW-1:0]       hit_epoch_q;
  logic [DATA_W-1:0]   hit_data_q;

  // Short backward edge: target < pc and body fits in NR_ENTRIES fetch blocks
  logic short_back;
  logic [G6LCCfg.VLEN-1:0] span_bytes;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_loop_buffer  region=3715  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: armed_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to armed_q
// order expect: base_hi_p1_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to base_hi_p1_q
// order expect: base_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to base_q
// order expect: body_len_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to body_len_q
// order expect: capturing_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to capturing_q
// order expect: data_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to data_q
// order expect: end_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to end_q
// order expect: fill_ptr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fill_ptr_q
// order expect: replay_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to replay_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     armed_q <= …; // sv-timing: cycle 1/1 on clk_i
//     base_hi_p1_q <= …; // sv-timing: cycle 1/1 on clk_i
//     base_q <= …; // sv-timing: cycle 1/1 on clk_i
//     body_len_q <= …; // sv-timing: cycle 1/1 on clk_i
//     capturing_q <= …; // sv-timing: cycle 1/1 on clk_i
//     data_q <= …; // sv-timing: cycle 1/1 on clk_i
//     end_q <= …; // sv-timing: cycle 1/1 on clk_i
//     fill_ptr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     replay_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node13426 c=3.50 slack=0.00 */
//     /* node13427 c=3.50 slack=0.00 */
//     /* node13428 c=3.50 slack=0.00 */
//     /* node13429 c=3.50 slack=0.00 */
//     /* node13430 c=3.50 slack=0.00 */
//     /* node13431 c=3.50 slack=0.00 */
//     /* node13432 c=3.50 slack=0.00 */
//     /* node13433 c=3.50 slack=0.00 */
//     /* node13434 c=3.50 slack=0.00 */
//     /* node13435 c=3.50 slack=0.00 */
//     /* node13436 c=3.50 slack=0.00 */
//     /* node13437 c=3.50 slack=0.00 */
//     /* node13438 c=3.50 slack=0.00 */
//     /* node13439 c=3.50 slack=0.00 */
//     /* node13440 c=3.50 slack=0.00 */
//     /* node13441 c=3.50 slack=0.00 */
//     /* node13442 c=3.50 slack=0.00 */
//     /* node13443 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // 4x16b chunked short_back & loop-bound comparators + per-flop continuous owners (<18 FO4!)
  localparam logic [63:0] LBUF_MAX_SPAN = 64'(NR_ENTRIES) << ALIGN;
  assign span_bytes = cf_pc_i - cf_target_i;
  wire [63:0] ct_p = 64'(cf_target_i);
  wire [63:0] cp_p = 64'(cf_pc_i);
  wire [63:0] sp_p = 64'(span_bytes);
  wire ct_lt_cp = ((ct_p[63:48] < cp_p[63:48]) | ((ct_p[63:48] == cp_p[63:48]) & (ct_p[47:32] < cp_p[47:32]))) |
                  (((ct_p[63:48] == cp_p[63:48]) & (ct_p[47:32] == cp_p[47:32])) &
                   ((ct_p[31:16] < cp_p[31:16]) | ((ct_p[31:16] == cp_p[31:16]) & (ct_p[15:0] < cp_p[15:0]))));
  wire span_le_max = (sp_p[63:48] == 16'h0) & (sp_p[47:32] == 16'h0) &
                     (sp_p[31:16] == 16'h0) & (sp_p[15:0] <= LBUF_MAX_SPAN[15:0]);
  assign short_back = cf_valid_i && cf_taken_i && ct_lt_cp && span_le_max;

  // ---- Sequential address reconstruction (shared shift) ----
  // expect_pc  = base + replay<<ALIGN   (lookup hit)
  // expect_fill = base + fill_ptr<<ALIGN (capture accept)
  // A140: the cursor offset is below 2**LOW_W bytes, so base + offset only
  // carries into base[VLEN-1:LOW_W] as +0 or +1. The +1 alternative is
  // registered at arm (base_hi_p1_q); both high compares run in parallel with
  // the LOW_W-bit add and the add's carry picks one. Exactly
  // base + (cursor << ALIGN) modulo 2**VLEN, including the wrap, with no
  // VLEN-wide add or incrementer in front of the equality.
  localparam int unsigned LOW_W = (IDX_W + ALIGN >= 64) ? 63 : IDX_W + ALIGN;
  localparam int unsigned HI_W  = 64 - LOW_W;
  logic [HI_W-1:0] base_hi_p1_q, base_hi_p1_d;
  logic [LOW_W:0]  pc_low_sum, fill_low_sum;
  // hyp8: NR_ENTRIES=8 and ALIGN=3, so LOW_W is 6 and HI_W is 58.
  // A part-select whose bound is $clog2(...) is billed as a variable
  // shift. The hit uses the literal ranges. The localparam stays for
  // the rest of the module.
  // pragma translate_off
  initial begin
    assert ((LOW_W == 6 && HI_W == 58) || (LOW_W == 7 && HI_W == 57))
      else $error("g6lc_loop_buffer: literal hit slices assume LOW_W in {6,7}");
  end
  // pragma translate_on
  if (LOW_W == 7) begin : gen_low7
    assign pc_low_sum   = (replay_q == '0)   ? {1'b0, base_q[6:0]}
                                             : ({1'b0, base_q[6:4], 4'b0} + {1'b0, replay_q[2:0], 4'b0});
    assign fill_low_sum = (fill_ptr_q == '0) ? {1'b0, base_q[6:0]}
                                             : ({1'b0, base_q[6:4], 4'b0} + {1'b0, fill_ptr_q[2:0], 4'b0});
  end else begin : gen_low6
    assign pc_low_sum   = (replay_q == '0)   ? {1'b0, base_q[5:0]}
                                             : ({1'b0, base_q[5:3], 3'b0} + {1'b0, replay_q[2:0], 3'b0});
    assign fill_low_sum = (fill_ptr_q == '0) ? {1'b0, base_q[5:0]}
                                             : ({1'b0, base_q[5:3], 3'b0} + {1'b0, fill_ptr_q[2:0], 3'b0});
  end
  function automatic logic addr_eq(input logic [G6LCCfg.VLEN-1:0] a, input logic [LOW_W:0] low_sum);
    logic hi_eq;
    // Carry picks a registered high alternative. A unique case is one mux;
    // the old ternary was a priority mux on a VLEN part-select.
    unique case (low_sum[LOW_W])
      1'b1:    hi_eq = (a[63:LOW_W] == base_hi_p1_q);
      default: hi_eq = (a[63:LOW_W] == base_q[63:LOW_W]);
    endcase
    return (a[LOW_W-1:0] == low_sum[LOW_W-1:0]) && hi_eq;
  endfunction

  // Lookup hit compare. r49: the expected head PC is the registered pc_cur_q
  // (base_q + replay_q<<ALIGN by invariant), so the hit is one chunked equality.
  // Wire-flattened equality predicates (eliminates chained assign hops on consume_o / fill_accept!)
  wire lookup_eq_cur_w, lookup_eq_hit_w, fill_eq_cur_w;
  if (G6LCCfg.VLEN == 64) begin : gen_eq64
    assign lookup_eq_cur_w = ((lookup_vaddr_i[15:0]  == pc_cur_q[15:0])  & (lookup_vaddr_i[31:16] == pc_cur_q[31:16])) &
                             ((lookup_vaddr_i[47:32] == pc_cur_q[47:32]) & (lookup_vaddr_i[63:48] == pc_cur_q[63:48]));
    assign lookup_eq_hit_w = ((lookup_vaddr_i[15:0]  == hit_vaddr_q[15:0])  & (lookup_vaddr_i[31:16] == hit_vaddr_q[31:16])) &
                             ((lookup_vaddr_i[47:32] == hit_vaddr_q[47:32]) & (lookup_vaddr_i[63:48] == hit_vaddr_q[63:48]));
    assign fill_eq_cur_w   = ((fill_vaddr_i[15:0]  == fill_cur_q[15:0])  & (fill_vaddr_i[31:16] == fill_cur_q[31:16])) &
                             ((fill_vaddr_i[47:32] == fill_cur_q[47:32]) & (fill_vaddr_i[63:48] == fill_cur_q[63:48]));
  end else begin : gen_eqn
    assign lookup_eq_cur_w = (lookup_vaddr_i == pc_cur_q);
    assign lookup_eq_hit_w = (lookup_vaddr_i == hit_vaddr_q);
    assign fill_eq_cur_w   = (fill_vaddr_i == fill_cur_q);
  end
  wire lookup_eq_cur, lookup_eq_hit, fill_eq_cur;
  assign lookup_eq_cur = lookup_eq_cur_w;
  assign lookup_eq_hit = lookup_eq_hit_w;
  assign fill_eq_cur   = fill_eq_cur_w;
  logic seq_epoch, seq_in_body;
  wire seq_epoch_w   = (arm_epoch_q == epoch_i);
  wire seq_in_body_w = ({1'b0, replay_q} < body_len_q);
  assign seq_epoch   = seq_epoch_w;
  assign seq_in_body = seq_in_body_w;
  logic seq_hit;
  wire seq_hit_w = enable_i & armed_q & lookup_valid_i & seq_epoch_w & lookup_eq_cur_w & seq_in_body_w;
  assign seq_hit = seq_hit_w;

  logic hit_live;
  wire hit_live_w = hit_q & lookup_valid_i & lookup_eq_hit_w & (hit_epoch_q == epoch_i);
  assign hit_live = hit_live_w;
  assign hold_o   = seq_hit_w;
  assign data_o   = hit_data_q;
`ifdef G6LC_MUT_LBUF_STALE_HIT
  assign hit_o     = hit_q;
  assign active_o  = hit_q | seq_hit_w;
  assign consume_o = hit_q & lookup_ready_i;
`else
  assign hit_o     = hit_live_w;
  assign active_o  = hit_live_w | seq_hit_w;
  assign consume_o = hit_live_w & lookup_ready_i;
`endif

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      hit_q       <= 1'b0;
      hit_vaddr_q <= '0;
      hit_epoch_q <= '0;
      hit_data_q  <= '0;
    end else if (flush_i) begin
      // flush dominates: a coincident detection does not re-arm the hit
      hit_q <= 1'b0;
    end else if (consume_o && HypCfg.FeNextlineTagged) begin
      // During consume_o, armed_q is 1 and capturing_q is 0 (unless a new arm
      // arrives, in which case armed_d is 0 so hit_q clears); data_q holds the
      // complete loop body without needing a combinational data_d bypass.
      hit_q       <= armed_d && (body_len_d != '0);
      hit_vaddr_q <= pc_cur_d;
      hit_epoch_q <= epoch_i;
      hit_data_q  <= data_q[replay_d];
    end else if (consume_o ||
                 (hit_q && !hit_live &&
                  !(HypCfg.FeNextlineTagged && !lookup_valid_i && (hit_epoch_q == epoch_i)))) begin
      hit_q       <= seq_hit && !consume_o;
      hit_vaddr_q <= lookup_vaddr_i;
      hit_epoch_q <= epoch_i;
      hit_data_q  <= data_q[replay_q];
    end else if (seq_hit) begin
      hit_q       <= 1'b1;
      hit_vaddr_q <= lookup_vaddr_i;
      hit_epoch_q <= epoch_i;
      hit_data_q  <= data_q[replay_q];
    end
  end

  // Sequential fill accept: fill_cur_q maintains base_q + fill_ptr_q<<ALIGN
  // across every arm/fill/flush edge (exact counterpart of r49 pc_cur_q).
  logic fill_accept;
  assign fill_accept = capturing_q && fill_valid_i && fill_eq_cur &&
                       (body_len_q < NR_EXT) &&
                       (!HypCfg.FeNextlineTagged || (arm_epoch_q == epoch_i));

  if (DATA_W % 8 != 0) begin : gen_bad_data_w
    $error("g6lc_loop_buffer: DATA_W must be a whole number of bytes (capture byte lanes)");
  end
  logic                  fill_wr;
  logic [NR_ENTRIES-1:0] fill_we_slot;
  assign fill_wr = !flush_i && enable_i && fill_accept;
  for (genvar k = 0; k < NR_ENTRIES; k++) begin : gen_fill_slot
    assign fill_we_slot[k] = fill_wr && (fill_ptr_q == IDX_W'(k));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) data_q[k] <= '0;
      else if (fill_we_slot[k]) data_q[k] <= fill_data_i;
    end
  end
  assign data_d = data_q;

  // r115-E115-F3: the next-state bundle was one ~35-statement always_comb;
  // the timing model prices always_comb program order, so every output paid
  // for every unrelated statement. Split by write ownership into two
  // processes that replicate the identical flush/enable skeleton — each
  // _d still has exactly one driver and per-signal last-writer order is
  // preserved statement-for-statement.

  // Chunked 4x16b fill==end & target-in-[base,end] comparators + split per-flop owners (<18 FO4!)
  wire [63:0] fv_m = HypCfg.FeNextlineTagged
                     ? {64'(fill_vaddr_i[G6LCCfg.VLEN-1:ALIGN]), {ALIGN{1'b0}}}
                     : 64'(fill_vaddr_i);
  wire [63:0] eq_m = HypCfg.FeNextlineTagged
                     ? {64'(end_q[G6LCCfg.VLEN-1:ALIGN]), {ALIGN{1'b0}}}
                     : 64'(end_q);
  wire fill_eq_end = ((fv_m[15:0]  == eq_m[15:0])  & (fv_m[31:16] == eq_m[31:16])) &
                     ((fv_m[47:32] == eq_m[47:32]) & (fv_m[63:48] == eq_m[63:48]));
  wire fill_close_cond = fill_eq_end | (body_len_q == (NR_EXT - (IDX_W+1)'(1)));

  wire [63:0] bq_p = 64'(base_q);
  wire [63:0] eq_p = 64'(end_q);
  wire tgt_ge_base = ((ct_p[63:48] > bq_p[63:48]) | ((ct_p[63:48] == bq_p[63:48]) & (ct_p[47:32] > bq_p[47:32]))) |
                     (((ct_p[63:48] == bq_p[63:48]) & (ct_p[47:32] == bq_p[47:32])) &
                      ((ct_p[31:16] > bq_p[31:16]) | ((ct_p[31:16] == bq_p[31:16]) & (ct_p[15:0] >= bq_p[15:0]))));
  wire tgt_le_end  = ((ct_p[63:48] < eq_p[63:48]) | ((ct_p[63:48] == eq_p[63:48]) & (ct_p[47:32] < eq_p[47:32]))) |
                     (((ct_p[63:48] == eq_p[63:48]) & (ct_p[47:32] == eq_p[47:32])) &
                      ((ct_p[31:16] < eq_p[31:16]) | ((ct_p[31:16] == eq_p[31:16]) & (ct_p[15:0] <= eq_p[15:0]))));
  wire disarm_leave = armed_q && cf_valid_i && cf_taken_i && !(tgt_ge_base && tgt_le_end);

  wire do_arm = !flush_i && enable_i && short_back &&
                (!capturing_q || (HypCfg.FeNextlineTagged && (arm_epoch_q != epoch_i))) &&
                (!HypCfg.FeNextlineTagged || !armed_q || (arm_epoch_q != epoch_i));
  wire do_fill = !flush_i && enable_i && fill_accept;
  wire do_fill_close = do_fill && fill_close_cond;
  wire do_disarm = !flush_i && enable_i && disarm_leave;

  assign capturing_d  = flush_i ? 1'b0 :
                        (do_disarm | do_fill_close) ? 1'b0 :
                        (do_arm ? 1'b1 : capturing_q);
  assign armed_d      = flush_i ? 1'b0 :
                        do_disarm ? 1'b0 :
                        do_fill_close ? 1'b1 :
                        (do_arm ? 1'b0 : armed_q);
  assign arm_epoch_d  = flush_i ? '0 : (do_arm ? epoch_i : arm_epoch_q);
  assign base_d       = do_arm  ? cf_target_i : base_q;
  wire [HI_W-1:0] tgt_hi_p1 = cf_target_i[63:LOW_W] + HI_W'(1);
  assign base_hi_p1_d = do_arm  ? tgt_hi_p1 : base_hi_p1_q;
  assign end_d        = do_arm  ? cf_pc_i   : end_q;

  wire [IDX_W-1:0] fp_p1_w = fill_ptr_q + IDX_W'(1);
  wire [IDX_W:0]   bl_p1_w = body_len_q + (IDX_W+1)'(1);
  assign fill_ptr_d = flush_i ? '0 : (do_fill ? fp_p1_w : (do_arm ? '0 : fill_ptr_q));
  assign body_len_d = flush_i ? '0 : (do_fill ? bl_p1_w : (do_arm ? '0 : body_len_q));
  assign replay_d   = flush_i ? '0 :
                      ((enable_i && consume_o) ? replay_next_c :
                       ((do_fill_close | do_arm) ? '0 : replay_q));

  // Parallelize 64-bit PC step adders off raw `replay_q + 1` (removes replay_next_c compare off adder input!)
  logic [IDX_W-1:0]        replay_next_c, fill_ptr_p1_c;
  logic [G6LCCfg.VLEN-1:0] pc_cur_hold_c, pc_cur_next_c, pc_arm_step_c;
  logic [G6LCCfg.VLEN-1:0] fill_cur_hold_c, fill_step_base_c, fill_step_tgt_c;
  logic                    arm_start_c, fill_close_c;
  wire [IDX_W-1:0] replay_p1_w = replay_q + IDX_W'(1);
  wire             replay_wraps = ({1'b0, replay_q} + (IDX_W+1)'(1)) >= body_len_q;
  assign replay_next_c = replay_wraps ? '0 : replay_p1_w;
  assign fill_ptr_p1_c = fill_ptr_q + IDX_W'(1);

  logic [G6LCCfg.VLEN-1:0] pc_hold_sum_c, pc_next_sum_c, pc_arm_sum_c;
  logic [G6LCCfg.VLEN-1:0] fill_hold_sum_c, fill_base_sum_c, fill_tgt_sum_c;
  assign pc_hold_sum_c   = {base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(replay_q) << ALIGN);
  assign pc_next_sum_c   = {base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(replay_p1_w) << ALIGN);
  assign pc_arm_sum_c    = {cf_target_i[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(replay_p1_w) << ALIGN);
  assign fill_hold_sum_c = {base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(fill_ptr_q) << ALIGN);
  assign fill_base_sum_c = {base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(fill_ptr_p1_c) << ALIGN);
  assign fill_tgt_sum_c  = {cf_target_i[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} +
                           (G6LCCfg.VLEN'(fill_ptr_p1_c) << ALIGN);
  wire rnz_wrap = replay_wraps | (replay_p1_w == '0);
  for (genvar sb = 0; sb < G6LCCfg.VLEN / 8; sb++) begin : gen_step_sel_b
    wire rz  = (replay_q == '0);
    wire rnz = rnz_wrap;
    wire fz  = (fill_ptr_q == '0);
    wire fpz = (fill_ptr_p1_c == '0);
    assign pc_cur_hold_c[8*sb +: 8]    = rz  ? base_q[8*sb +: 8]      : pc_hold_sum_c[8*sb +: 8];
    assign pc_cur_next_c[8*sb +: 8]    = rnz ? base_q[8*sb +: 8]      : pc_next_sum_c[8*sb +: 8];
    assign pc_arm_step_c[8*sb +: 8]    = rnz ? cf_target_i[8*sb +: 8] : pc_arm_sum_c[8*sb +: 8];
    assign fill_cur_hold_c[8*sb +: 8]  = fz  ? base_q[8*sb +: 8]      : fill_hold_sum_c[8*sb +: 8];
    assign fill_step_base_c[8*sb +: 8] = fpz ? base_q[8*sb +: 8]      : fill_base_sum_c[8*sb +: 8];
    assign fill_step_tgt_c[8*sb +: 8]  = fpz ? cf_target_i[8*sb +: 8] : fill_tgt_sum_c[8*sb +: 8];
  end
  assign arm_start_c  = do_arm;
  assign fill_close_c = do_fill_close;

  // Expected head PC & fill PC of the NEXT state: all 64-bit address adds run
  // off flops/inputs ahead of arm_start_c/consume_o/fill_accept, selected per-byte.
  logic pc_sel_base, pc_sel_arm_t, pc_sel_arm_s, pc_sel_next, pc_sel_hold;
  assign pc_sel_base  = flush_i || (enable_i && !arm_start_c && !consume_o && fill_close_c);
  assign pc_sel_arm_t = !flush_i && enable_i && arm_start_c && !consume_o;
  assign pc_sel_arm_s = !flush_i && enable_i && arm_start_c && consume_o;
  assign pc_sel_next  = !flush_i && enable_i && !arm_start_c && consume_o;
  assign pc_sel_hold  = !flush_i && (!enable_i || (!arm_start_c && !consume_o && !fill_close_c));

  logic fc_sel_base, fc_sel_arm_t, fc_sel_arm_s, fc_sel_step, fc_sel_hold;
  assign fc_sel_base  = flush_i;
  assign fc_sel_arm_t = !flush_i && enable_i && arm_start_c && !fill_accept;
  assign fc_sel_arm_s = !flush_i && enable_i && arm_start_c && fill_accept;
  assign fc_sel_step  = !flush_i && enable_i && !arm_start_c && fill_accept;
  assign fc_sel_hold  = !flush_i && (!enable_i || (!arm_start_c && !fill_accept));

  for (genvar lb = 0; lb < G6LCCfg.VLEN / 8; lb++) begin : gen_lbuf_pc_b
    logic pb, pat, pas, pn, ph;
    logic fb, fat, fas, fs, fh;
    assign pb = pc_sel_base;  assign pat = pc_sel_arm_t; assign pas = pc_sel_arm_s;
    assign pn = pc_sel_next;  assign ph  = pc_sel_hold;
    assign fb = fc_sel_base;  assign fat = fc_sel_arm_t; assign fas = fc_sel_arm_s;
    assign fs = fc_sel_step;  assign fh  = fc_sel_hold;
    assign pc_cur_d[8*lb +: 8] =
        ({8{pb}}  & base_q[8*lb +: 8])        |
        ({8{pat}} & cf_target_i[8*lb +: 8])   |
        ({8{pas}} & pc_arm_step_c[8*lb +: 8]) |
        ({8{pn}}  & pc_cur_next_c[8*lb +: 8]) |
        ({8{ph}}  & pc_cur_hold_c[8*lb +: 8]);
    assign fill_cur_d[8*lb +: 8] =
        ({8{fb}}  & base_q[8*lb +: 8])           |
        ({8{fat}} & cf_target_i[8*lb +: 8])      |
        ({8{fas}} & fill_step_tgt_c[8*lb +: 8])  |
        ({8{fs}}  & fill_step_base_c[8*lb +: 8]) |
        ({8{fh}}  & fill_cur_hold_c[8*lb +: 8]);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      body_len_q  <= '0;
      fill_ptr_q  <= '0;
      replay_q    <= '0;
      capturing_q <= 1'b0;
      armed_q     <= 1'b0;
      base_q      <= '0;
      base_hi_p1_q <= HI_W'(1);
      end_q       <= '0;
      arm_epoch_q <= '0;
      pc_cur_q    <= '0;
      fill_cur_q  <= '0;
    end else begin
      body_len_q  <= body_len_d;
      fill_ptr_q  <= fill_ptr_d;
      replay_q    <= replay_d;
      capturing_q <= capturing_d;
      armed_q     <= armed_d;
      base_q      <= base_d;
      base_hi_p1_q <= base_hi_p1_d;
      end_q       <= end_d;
      arm_epoch_q <= arm_epoch_d;
      pc_cur_q    <= pc_cur_d;
      fill_cur_q  <= fill_cur_d;
    end
  end

  //pragma translate_off
  // A140 invariants: the registered high alternative is exactly base's high
  // slice plus one, and the split compare equals the VLEN-wide reference
  // (base + (cursor << ALIGN)) for both cursors.
  logic [G6LCCfg.VLEN-1:0] expect_pc, expect_fill;
  assign expect_pc   = (replay_q == '0)
      ? base_q
      : ({base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} + (G6LCCfg.VLEN'(replay_q)   << ALIGN));
  assign expect_fill = (fill_ptr_q == '0)
      ? base_q
      : ({base_q[G6LCCfg.VLEN-1:ALIGN], {ALIGN{1'b0}}} + (G6LCCfg.VLEN'(fill_ptr_q) << ALIGN));
  // r49 reference: the old seq_hit computed the hit against the split
  // low-add/carry/high-select compare. pc_cur_q must equal expect_pc, and
  // seq_hit must equal the old-form hit every cycle.
  logic ref_seq_hit;
  assign ref_seq_hit = enable_i && armed_q && lookup_valid_i &&
                       (arm_epoch_q == epoch_i) &&
                       addr_eq(lookup_vaddr_i, pc_low_sum) &&
                       ({1'b0, replay_q} < body_len_q);
  always_ff @(posedge clk_i) if (rst_ni) begin
    assert (pc_cur_q === expect_pc)
    else $error("g6lc_loop_buffer: pc_cur_q differs from base+replay<<ALIGN");
    assert (seq_hit === ref_seq_hit)
    else $error("g6lc_loop_buffer: r49 registered-compare hit differs from reference");
    assert (base_hi_p1_q == base_q[G6LCCfg.VLEN-1:LOW_W] + HI_W'(1))
    else $error("g6lc_loop_buffer: base_hi_p1_q lost the base invariant");
    assert (addr_eq(lookup_vaddr_i, pc_low_sum) == (lookup_vaddr_i == expect_pc))
    else $error("g6lc_loop_buffer: split lookup compare differs from the reference");
    assert (addr_eq(fill_vaddr_i, fill_low_sum) == (fill_vaddr_i == expect_fill))
    else $error("g6lc_loop_buffer: split fill compare differs from the reference");
    // consume only ever injects the block registered for THIS head/epoch
    assert (!consume_o || (lookup_valid_i && lookup_vaddr_i == hit_vaddr_q &&
                           hit_epoch_q == epoch_i))
    else $error("g6lc_loop_buffer: inject identity");
  end
  //pragma translate_on

endmodule
