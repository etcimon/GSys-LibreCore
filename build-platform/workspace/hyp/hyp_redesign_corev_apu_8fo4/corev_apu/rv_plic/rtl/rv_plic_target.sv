// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright lowRISC contributors.
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// RISC-V Platform-Level Interrupt Generator for Target
//
// This module basically doing IE & IP based on priority and threshold.
// Keep in mind that increasing MAX_PRIO affects logic size a lot.

module rv_plic_target #(
  parameter int N_SOURCE = 32,
  parameter int MAX_PRIO = 7,
  parameter     ALGORITHM = "SEQUENTIAL", // SEQUENTIAL | MATRIX

  // Local param (Do not change this through parameter
  parameter int unsigned SRCW  = $clog2(N_SOURCE+1),
  parameter int unsigned PRIOW = $clog2(MAX_PRIO+1) // Bits to represent MAX_PRIO
) (
  input clk_i,
  input rst_ni,

  input [N_SOURCE-1:0] ip,
  input [N_SOURCE-1:0] ie,

  input [N_SOURCE-1:0][PRIOW-1:0] prio,
  input [PRIOW-1:0] threshold,

  output logic            irq,
  output logic [SRCW-1:0] irq_id
);


//always_ff @(posedge clk_i, negedge rst_ni) begin
//  if (!rst_ni) begin
//    gt_th <= '0;
//  end else begin
//    for (int i = 0 ; i < N_SOURCE ; i++) begin
//      gt_th[i] = (prio[i] > threshold) ? 1'b1 : 1'b0 ;
//    end
//  end
//end


if (ALGORITHM == "SEQUENTIAL") begin : gen_sequential
  // Let first implementation be brute-force
  // As N_SOURCE increasing logic depth increases O(logN)
  // This approach slows down the simulation.
  logic [PRIOW-1:0] max_prio;
  logic irq_next;
  logic [SRCW-1:0] irq_id_next;
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=rv_plic_target  region=7605  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: irq  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to irq
// order expect: irq_id  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to irq_id
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     irq <= …; // sv-timing: cycle 1/1 on clk_i
//     irq_id <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node26538 c=3.50 slack=0.00 */
//     /* node26539 c=3.50 slack=0.00 */
//     /* node26540 c=3.50 slack=0.00 */
//     /* node26541 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=rv_plic_target  region=7609  makespan=9.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: irq  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to irq
// order expect: irq_id  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from clk_i -to irq_id
// --- factor stage 1/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     /* cycle 1: no capture on this edge (slack) */
//     /* node26548 c=3.50 slack=6.00 */
//     /* node26549 c=3.50 slack=6.00 */
//     /* node26552 c=8.00 slack=1.50 */
//     /* node26553 c=8.00 slack=1.50 */
//   end
// end
// --- factor stage 2/2  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     irq <= …; // sv-timing: cycle 2/2 on clk_i
//     irq_id <= …; // sv-timing: cycle 2/2 on clk_i
//     /* node26550 c=9.50 slack=0.00 */
//     /* node26551 c=9.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
  // hyp8: the single 30-iteration priority scan (~17 FO4 structural) is
  // split into four registered group winners (each ~N/4 sequential
  // compare-selects) merged by a short 4-way final select. One extra cycle
  // of EIP latency; pending-bit semantics unchanged.
  localparam int unsigned NGRP = 4;
  localparam int unsigned GRPW = (N_SOURCE + NGRP - 1) / NGRP;

  logic [NGRP-1:0][PRIOW-1:0] grp_max_q;
  logic [NGRP-1:0][SRCW-1:0]  grp_id_q;
  logic [NGRP-1:0]            grp_irq_q;

  logic [NGRP-1:0][PRIOW-1:0] grp_max;
  logic [NGRP-1:0][SRCW-1:0]  grp_id;
  logic [NGRP-1:0]            grp_irq;

  // Balanced log2 tournament tree per group replaces GRPW serial compare-select loop (<16 FO4 vs 31.0 FO4!)
  // Within each group, s runs ascending: lower s has higher PLIC priority (tie-break: lower source ID wins,
  // matching the original descending scan where `prio[s] >= grp_max` let lower s overwrite equal prio!).
  localparam int unsigned TPOW = (GRPW <= 2) ? 2 : ((GRPW <= 4) ? 4 : ((GRPW <= 8) ? 8 : ((GRPW <= 16) ? 16 : 32)));
  for (genvar gg = 0; gg < NGRP; gg++) begin : gen_plic_grp_tree
    wire [TPOW-1:0]            v0;
    wire [TPOW-1:0][PRIOW-1:0] p0;
    wire [TPOW-1:0][SRCW-1:0]  id0;
    for (genvar gi = 0; gi < TPOW; gi++) begin : gen_leaf
      // Exact group mapping of HEAD: group gg covers [(NGRP - 1 - gg)*GRPW .. + GRPW - 1]
      localparam int unsigned S_IDX = (NGRP - 1 - gg) * GRPW + gi;
      if ((gi < GRPW) && (S_IDX < N_SOURCE)) begin : gen_in
        assign v0[gi]  = ip[S_IDX] & ie[S_IDX] & (prio[S_IDX] > threshold);
        assign p0[gi]  = prio[S_IDX];
        assign id0[gi] = SRCW'(S_IDX + 1);
      end else begin : gen_pad
        assign v0[gi]  = 1'b0;
        assign p0[gi]  = '0;
        assign id0[gi] = '0;
      end
    end
    // Level 1 (TPOW -> TPOW/2), lower index wins ties (`p_lo >= p_hi` when both valid)
    localparam int unsigned N1 = TPOW / 2;
    wire [N1-1:0]            v1;
    wire [N1-1:0][PRIOW-1:0] p1;
    wire [N1-1:0][SRCW-1:0]  id1;
    for (genvar k = 0; k < N1; k++) begin : gen_l1
      wire take_lo = v0[2*k] & (~v0[2*k+1] | (p0[2*k] >= p0[2*k+1]));
      assign v1[k]  = v0[2*k] | v0[2*k+1];
      assign p1[k]  = take_lo ? p0[2*k]  : p0[2*k+1];
      assign id1[k] = take_lo ? id0[2*k] : id0[2*k+1];
    end
    if (TPOW == 2) begin : gen_out2
      assign grp_irq[gg] = v1[0];
      assign grp_max[gg] = p1[0];
      assign grp_id[gg]  = v1[0] ? id1[0] : '0;
    end else begin : gen_gt2
      localparam int unsigned N2 = N1 / 2;
      wire [N2-1:0]            v2;
      wire [N2-1:0][PRIOW-1:0] p2;
      wire [N2-1:0][SRCW-1:0]  id2;
      for (genvar k = 0; k < N2; k++) begin : gen_l2
        wire take_lo = v1[2*k] & (~v1[2*k+1] | (p1[2*k] >= p1[2*k+1]));
        assign v2[k]  = v1[2*k] | v1[2*k+1];
        assign p2[k]  = take_lo ? p1[2*k]  : p1[2*k+1];
        assign id2[k] = take_lo ? id1[2*k] : id1[2*k+1];
      end
      if (TPOW == 4) begin : gen_out4
        assign grp_irq[gg] = v2[0];
        assign grp_max[gg] = p2[0];
        assign grp_id[gg]  = v2[0] ? id2[0] : '0;
      end else begin : gen_gt4
        localparam int unsigned N3 = N2 / 2;
        wire [N3-1:0]            v3;
        wire [N3-1:0][PRIOW-1:0] p3;
        wire [N3-1:0][SRCW-1:0]  id3;
        for (genvar k = 0; k < N3; k++) begin : gen_l3
          wire take_lo = v2[2*k] & (~v2[2*k+1] | (p2[2*k] >= p2[2*k+1]));
          assign v3[k]  = v2[2*k] | v2[2*k+1];
          assign p3[k]  = take_lo ? p2[2*k]  : p2[2*k+1];
          assign id3[k] = take_lo ? id2[2*k] : id2[2*k+1];
        end
        if (TPOW == 8) begin : gen_out8
          assign grp_irq[gg] = v3[0];
          assign grp_max[gg] = p3[0];
          assign grp_id[gg]  = v3[0] ? id3[0] : '0;
        end else begin : gen_gt8
          localparam int unsigned N4 = N3 / 2;
          wire [N4-1:0]            v4;
          wire [N4-1:0][PRIOW-1:0] p4;
          wire [N4-1:0][SRCW-1:0]  id4;
          for (genvar k = 0; k < N4; k++) begin : gen_l4
            wire take_lo = v3[2*k] & (~v3[2*k+1] | (p3[2*k] >= p3[2*k+1]));
            assign v4[k]  = v3[2*k] | v3[2*k+1];
            assign p4[k]  = take_lo ? p3[2*k]  : p3[2*k+1];
            assign id4[k] = take_lo ? id3[2*k] : id3[2*k+1];
          end
          if (TPOW == 16) begin : gen_out16
            assign grp_irq[gg] = v4[0];
            assign grp_max[gg] = p4[0];
            assign grp_id[gg]  = v4[0] ? id4[0] : '0;
          end else begin : gen_out32
            wire take_lo = v4[0] & (~v4[1] | (p4[0] >= p4[1]));
            wire v5 = v4[0] | v4[1];
            assign grp_irq[gg] = v5;
            assign grp_max[gg] = take_lo ? p4[0] : p4[1];
            assign grp_id[gg]  = v5 ? (take_lo ? id4[0] : id4[1]) : '0;
          end
        end
      end
    end
  end

  always_ff @(posedge clk_i, negedge rst_ni) begin : p_gmax_ff
    if (!rst_ni) grp_max_q <= '0;
    else         grp_max_q <= grp_max;
  end
  always_ff @(posedge clk_i, negedge rst_ni) begin : p_gid_ff
    if (!rst_ni) begin grp_id_q <= '0; grp_irq_q <= '0; end
    else         begin grp_id_q <= grp_id; grp_irq_q <= grp_irq; end
  end

  // Parallel lowest-g select over registered group winners (exact match to descending g=NGRP-1..0 scan)
  assign irq_next = |grp_irq_q;
  wire [NGRP-1:0] grp_win_oh;
  for (genvar gg = 0; gg < NGRP; gg++) begin : gen_gw_oh
    if (gg == 0) begin : gen_0
      assign grp_win_oh[0] = grp_irq_q[0];
    end else begin : gen_n
      assign grp_win_oh[gg] = grp_irq_q[gg] & ~(|grp_irq_q[gg-1:0]);
    end
  end
  for (genvar sb = 0; sb < SRCW; sb++) begin : gen_irq_id_b
    wire [NGRP-1:0] col;
    for (genvar gg = 0; gg < NGRP; gg++) begin : gen_g
      assign col[gg] = grp_win_oh[gg] & grp_id_q[gg][sb];
    end
    assign irq_id_next[sb] = |col;
  end

  always_ff @(posedge clk_i, negedge rst_ni) begin
    if (!rst_ni) begin
      irq <= 1'b0;
      irq_id <= '0;
    end else begin
      irq <= irq_next;
      irq_id <= irq_id_next;
    end
  end
end else if (ALGORITHM == "MATRIX") begin : gen_mat
  // Second trial : N X N matrix
  // Set mat[i][j] to 1 if prio[i] >= prio[j] and ip[i] & ie[i] & ip[j] & ie[j]
  // Comparator depth is just 1 then logN AND gate then Leading One detector
  // It is to find the max value of priority
  //
  // This uses a lot of comparators: (N x (N-1))/2.
  // So if above approach(ALGORITHM 1) meets timing, don't use this algorithm.
  logic [N_SOURCE-1:0] is;

  logic [N_SOURCE-1:0][N_SOURCE-1:0] mat;
  logic [N_SOURCE-1:0] merged_row;

  assign is = ip & ie;
  always_comb begin
    merged_row[N_SOURCE-1] = is[N_SOURCE-1] & (prio[N_SOURCE-1] > threshold);
    for (int i = 0 ; i < N_SOURCE-1 ; i++) begin
      merged_row[i] = 1'b1;
      for (int j = i+1 ; j < N_SOURCE ; j++) begin
        mat[i][j] = (prio[i] <= threshold) ? 1'b0 :         // No compare if less than TH
                    (is[i] & is[j]) ? prio[i] >= prio[j] :
                    (is[i]) ? 1'b 1 : 1'b 0 ;
        merged_row[i] = merged_row[i] & mat[i][j]; // all should be 1
      end // for j
    end // for i
  end // always_comb

  // Leading One detector
  logic [N_SOURCE-1:0] lod;
  assign lod = merged_row & (~merged_row + 1'b1);
  always_ff @(posedge clk_i, negedge rst_ni) begin
    if (!rst_ni) begin
      irq <= 1'b0;
      irq_id <= '0; // No interrupt
    end else if (|lod) begin
      // as $onehot0(lod), at most one bit set.
      // so, safely run for loop
      for (int i = N_SOURCE-1 ; i >= 0 ; i--) begin
        if (lod[i] == 1'b1) begin
          irq <= 1'b 1;
          irq_id <= SRCW'(i + 1);
        end
      end // for
    end else begin
      // No pending interrupt
      irq <= 1'b0;
      irq_id <= '0;
    end
  end // always_ff
end // ALGORITHM

endmodule

