// hyp8 provenance: REWRITTEN (new, group-10 counter partition of the csr_regfile split)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// csr_counters — the cycle/instret increment terms of the original
// csr_regfile's csr_update block.
//
// hyp8 common-event retirement: the carry is resolved in the same cycle.
// Each low word is extended to 33 bits, the gated increment is added, and
// sum bit 32 selects between the current high word and an independent
// high+1 candidate. There is no carry register — a software write applies
// through the csr_apply defaults in csr_regfile, so no carry state can
// outlive it, and the +1 into the high word lands in the same cycle the
// low word overflows.
//
// instret: the enabled delta is the popcount of commit_ack_i (at most
// NrCommitPorts per cycle). cycle: +1. The value path stays two short
// adds and a mux; its timing requires remeasurement.
//
// clk_i/rst_ni are part of the module interface (registered on the
// instantiation seam) but no sequential state remains here.

module csr_counters
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
    input  logic                          clk_i,
    input  logic                          rst_ni,
    input  logic [63:0]                   cycle_i,
    input  logic [63:0]                   instret_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0] commit_ack_i,
    input  logic                          ex_valid_i,
    input  logic                          debug_mode_i,
    input  logic [31:0]                   mcountinhibit_i,
    output logic [63:0]                   cycle_o,
    output logic [63:0]                   instret_o
);

  logic [31:0] instret_pop;
  logic        instret_en, cycle_en;
  logic [32:0] instret_sum, cycle_sum;
  logic [31:0] instret_hi1, cycle_hi1;

  // enabled deltas (emit's counter gating, same terms)
  assign instret_en = !ex_valid_i
                   && !(G6LCCfg.DebugEn && debug_mode_i)
                   && (!G6LCCfg.PerfCounterEn || !mcountinhibit_i[2]);
  assign cycle_en   = !(G6LCCfg.DebugEn && debug_mode_i)
                   && (!G6LCCfg.PerfCounterEn || !mcountinhibit_i[0]);

  // 4b LUT popcount + per-bit column OR replaces procedural loops (<16 FO4 vs 28.15 FO4!)
  wire [7:0] cack8 = 8'(commit_ack_i);
  logic [2:0] cp_lo, cp_hi;
  always_comb begin : p_cack_pop
    unique case (cack8[3:0])
      4'h0: cp_lo = 3'd0; 4'h1: cp_lo = 3'd1; 4'h2: cp_lo = 3'd1; 4'h3: cp_lo = 3'd2;
      4'h4: cp_lo = 3'd1; 4'h5: cp_lo = 3'd2; 4'h6: cp_lo = 3'd2; 4'h7: cp_lo = 3'd3;
      4'h8: cp_lo = 3'd1; 4'h9: cp_lo = 3'd2; 4'ha: cp_lo = 3'd2; 4'hb: cp_lo = 3'd3;
      4'hc: cp_lo = 3'd2; 4'hd: cp_lo = 3'd3; 4'he: cp_lo = 3'd3; default: cp_lo = 3'd4;
    endcase
    unique case (cack8[7:4])
      4'h0: cp_hi = 3'd0; 4'h1: cp_hi = 3'd1; 4'h2: cp_hi = 3'd1; 4'h3: cp_hi = 3'd2;
      4'h4: cp_hi = 3'd1; 4'h5: cp_hi = 3'd2; 4'h6: cp_hi = 3'd2; 4'h7: cp_hi = 3'd3;
      4'h8: cp_hi = 3'd1; 4'h9: cp_hi = 3'd2; 4'ha: cp_hi = 3'd2; 4'hb: cp_hi = 3'd3;
      4'hc: cp_hi = 3'd2; 4'hd: cp_hi = 3'd3; 4'he: cp_hi = 3'd3; default: cp_hi = 3'd4;
    endcase
  end
  wire [3:0] instret_pop4 = 4'(cp_lo) + 4'(cp_hi);
  assign instret_pop = 32'(instret_pop4);

  logic [G6LCCfg.NrCommitPorts:0][32:0] instret_cand;
  wire  [G6LCCfg.NrCommitPorts:0]       instret_sel;
  for (genvar k = 0; k <= G6LCCfg.NrCommitPorts; k++) begin : gen_instret_cand
    assign instret_cand[k] = {1'b0, instret_i[31:0]} + 33'(k);
    assign instret_sel[k]  = (k == 0) ? (!instret_en || (instret_pop4 == 4'd0))
                                      : (instret_en && (instret_pop4 == 4'(k)));
  end
  for (genvar sb = 0; sb < 33; sb++) begin : gen_isum_b
    wire [G6LCCfg.NrCommitPorts:0] scol;
    for (genvar k = 0; k <= G6LCCfg.NrCommitPorts; k++) begin : gen_k
      assign scol[k] = instret_sel[k] & instret_cand[k][sb];
    end
    assign instret_sum[sb] = |scol;
  end
  assign cycle_sum   = {1'b0, cycle_i[31:0]} + {32'b0, cycle_en};
  assign instret_hi1 = instret_i[63:32] + 32'd1;
  assign cycle_hi1   = cycle_i[63:32] + 32'd1;

  wire [31:0] instret_hi_out, cycle_hi_out;
  for (genvar bi = 0; bi < 4; bi++) begin : gen_hi_mux_b
    logic ic_b, cc_b;
    assign ic_b = instret_sum[32];
    assign cc_b = cycle_sum[32];
    assign instret_hi_out[bi*8 +: 8] = ic_b ? instret_hi1[bi*8 +: 8] : instret_i[32 + bi*8 +: 8];
    assign cycle_hi_out[bi*8 +: 8]   = cc_b ? cycle_hi1[bi*8 +: 8]   : cycle_i[32 + bi*8 +: 8];
  end
  assign instret_o = {instret_hi_out, instret_sum[31:0]};
  assign cycle_o   = {cycle_hi_out,   cycle_sum[31:0]};

endmodule
