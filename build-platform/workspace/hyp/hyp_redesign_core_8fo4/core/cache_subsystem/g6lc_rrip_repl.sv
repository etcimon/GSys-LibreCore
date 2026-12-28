// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Versions of this file released before 2026-08-05 were additionally available
// under Apache-2.0 WITH SHL-2.1; that grant is irrevocable for those versions.
//
// U3 SRRIP / DRRIP replacement (Jaleel et al., ISCA 2010).
// Best policy for scan-resistant streaming (skb / memcpy) that must not thrash
// a small working set — far better than PLRU on that pattern.
//
// SRRIP:  RRPV in {0..2^M-1}, insert at RRPV_MAX-1, hit → 0, victim = max RRPV
//         (age all if none at max).
// DRRIP:  set dueling between SRRIP (insert MAX-1) and BRRIP (insert MAX with
//         probability ~1/32) using a PSEL saturating counter.

module g6lc_rrip_repl
  import g6lc_core_pkg::*;
#(
    parameter int unsigned NR_SETS  = 128,
    parameter int unsigned NR_WAYS  = 4,
    parameter int unsigned RRPV_BITS = 2,
    parameter bit          DRRIP_EN  = 1'b0
) (
    input  logic                       clk_i,
    input  logic                       rst_ni,
    // Hit / promote
    input  logic                       updt_i,
    input  logic [$clog2(NR_SETS)-1:0] updt_set_i,
    input  logic [NR_WAYS-1:0]         updt_way_i,   // one-hot
    // Victim select among candidates
    input  logic                       sel_i,
    input  logic [NR_WAYS-1:0]         sel_valid_i,  // ways eligible for eviction
    input  logic [$clog2(NR_SETS)-1:0] sel_set_i,
    output logic [NR_WAYS-1:0]         sel_way_o,    // one-hot victim
    // Install on fill (one-hot way that is being filled)
    input  logic                       fill_i,
    input  logic [$clog2(NR_SETS)-1:0] fill_set_i,
    input  logic [NR_WAYS-1:0]         fill_way_i
);

  localparam int unsigned SET_W = (NR_SETS <= 1) ? 1 : $clog2(NR_SETS);
  localparam logic [RRPV_BITS-1:0] RRPV_MAX = {RRPV_BITS{1'b1}};
  localparam logic [RRPV_BITS-1:0] RRPV_LONG = RRPV_MAX - {{(RRPV_BITS - 1) {1'b0}}, 1'b1};

  logic [NR_SETS-1:0][NR_WAYS-1:0][RRPV_BITS-1:0] rrpv_q, rrpv_d;
  // PSEL for DRRIP set dueling: MSB=1 → favor BRRIP, 0 → favor SRRIP
  logic [9:0] psel_q, psel_d;
  logic [4:0] lfsr_q, lfsr_d;

  logic [RRPV_BITS-1:0] best_rrpv;
  logic [NR_WAYS-1:0]   cand_ways;
  logic                 use_brrip;

  // Victim: highest RRPV among eligible ways, then the lowest index.
  // Same choice as the reference scan in core/cache_subsystem. Invalid
  // ways contribute 0 and are excluded from the one-hot by sel_valid.
  localparam int unsigned WAY_LV = (NR_WAYS <= 1) ? 1 : $clog2(NR_WAYS);
  logic [WAY_LV:0][NR_WAYS-1:0][RRPV_BITS-1:0] vmax;
  for (genvar w = 0; w < NR_WAYS; w++) begin : gen_vmax0
    assign vmax[0][w] = sel_valid_i[w] ? rrpv_q[sel_set_i][w] : '0;
  end
  for (genvar lvl = 0; lvl < WAY_LV; lvl++) begin : gen_vmax
    for (genvar i = 0; i < (NR_WAYS >> (lvl + 1)); i++) begin : gen_pair
      assign vmax[lvl+1][i] = (vmax[lvl][2*i] >= vmax[lvl][2*i+1])
                            ? vmax[lvl][2*i] : vmax[lvl][2*i+1];
    end
  end
  assign best_rrpv = vmax[WAY_LV][0];
  for (genvar w = 0; w < NR_WAYS; w++) begin : gen_cand
    assign cand_ways[w] = sel_i && sel_valid_i[w] &&
                          (rrpv_q[sel_set_i][w] == best_rrpv);
  end
  // Lowest set bit via log-depth prefix OR (zero adder — H-PT6)
  wire [NR_WAYS-1:0] pick_src = (|cand_ways) ? cand_ways : sel_valid_i;
  for (genvar w = 0; w < NR_WAYS; w++) begin : gen_sel_way_lsb
    if (w == 0) begin : gen_w0
      assign sel_way_o[0] = sel_i & pick_src[0];
    end else begin : gen_wn
      assign sel_way_o[w] = sel_i & pick_src[w] & ~(|pick_src[w-1:0]);
    end
  end

  // Row-local per-set RRPV update (eliminates 128:1 dynamic rrpv_q[fill_set_i] mux — H-PT2)
  assign use_brrip = DRRIP_EN && (fill_set_i != '0) &&
                     ((fill_set_i == SET_W'(1)) || psel_q[9]);
  wire [RRPV_BITS-1:0] fill_ins_val = use_brrip ? ((lfsr_q == '0) ? RRPV_LONG : RRPV_MAX)
                                                : RRPV_LONG;

  assign lfsr_d = fill_i ? {lfsr_q[3:0], lfsr_q[4] ^ lfsr_q[2]} : lfsr_q;
  assign psel_d = (DRRIP_EN && fill_i && (fill_set_i == '0) && (psel_q != '0))
                  ? (psel_q - 10'd1) :
                  (DRRIP_EN && fill_i && (fill_set_i == SET_W'(1)) && (psel_q != 10'h3ff))
                  ? (psel_q + 10'd1) : psel_q;

  for (genvar s = 0; s < NR_SETS; s++) begin : gen_rrpv_s
    wire hit_fill_s = fill_i && (fill_set_i == SET_W'(s));
    wire hit_updt_s = updt_i && (updt_set_i == SET_W'(s));
    logic [NR_WAYS-1:0][RRPV_BITS-1:0] pre_s;
    logic [NR_WAYS-1:0]                wmax_s;
    for (genvar w = 0; w < NR_WAYS; w++) begin : gen_pre_w
      assign pre_s[w]  = (hit_fill_s && fill_way_i[w]) ? fill_ins_val :
                         (hit_updt_s && updt_way_i[w]) ? '0 : rrpv_q[s][w];
      assign wmax_s[w] = (pre_s[w] == RRPV_MAX);
    end
    wire any_max_s = |wmax_s;
    for (genvar w = 0; w < NR_WAYS; w++) begin : gen_rrpv_w
      assign rrpv_d[s][w] = (hit_fill_s && !any_max_s && !wmax_s[w])
                            ? (pre_s[w] + {{RRPV_BITS-1{1'b0}}, 1'b1})
                            : pre_s[w];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // Distant re-reference on reset
      for (int unsigned s = 0; s < NR_SETS; s++)
        for (int unsigned w = 0; w < NR_WAYS; w++) rrpv_q[s][w] <= RRPV_MAX;
      psel_q <= 10'h200;  // mid
      lfsr_q <= 5'h1f;
    end else begin
      rrpv_q <= rrpv_d;
      psel_q <= psel_d;
      lfsr_q <= lfsr_d;
    end
  end

endmodule
