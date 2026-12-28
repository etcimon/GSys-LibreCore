// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Accepted instruction-stream successor for prediction-only restarts.
// Queue-owned CF metadata survives an override, so its predicted successor
// must survive too. NoCF advances by instruction length; unconsumed slots
// cannot move the frontier. The caller owns the hart bank and redirect state.
module g6lc_fe_frontier
  import g6lc_core_pkg::*;
#(
  parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
  input logic [G6LCCfg.VLEN-1:0] resume_pc_i,
  input logic [G6LCCfg.INSTR_PER_FETCH-1:0] consumed_i,
  input logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] addr_i,
  input logic [G6LCCfg.INSTR_PER_FETCH-1:0][31:0] instr_i,
  input cf_t [G6LCCfg.INSTR_PER_FETCH-1:0] cf_type_i,
  input logic [G6LCCfg.VLEN-1:0] predict_address_i,
  output logic [G6LCCfg.VLEN-1:0] resume_pc_o
);
  // Caller-purpose separation: addr_i and instr_i arrive from instr_realign
  // stage-B registers (early), whereas consumed_i arrives from instr_queue
  // (late). Precompute each slot's fallthrough PC off the early flops and use
  // a highest-set one-hot gather on consumed_i so no adder sits after consumed_i.
  localparam int unsigned N = G6LCCfg.INSTR_PER_FETCH;
  logic [N-1:0][G6LCCfg.VLEN-1:0] slot_fallthrough, slot_succ;
  logic [N-1:0]                   last_con;
  logic                           none_con;

  for (genvar i = 0; i < N; i++) begin : gen_slot_ft
    // Pre-add +2 and +4 in parallel off addr_i[i] and mux on RVC prefix (&instr_i[i][1:0]) (<15 FO4!)
    wire [G6LCCfg.VLEN-1:0] a_p2 = addr_i[i] + {{G6LCCfg.VLEN-2{1'b0}}, 2'd2};
    wire [G6LCCfg.VLEN-1:0] a_p4 = addr_i[i] + {{G6LCCfg.VLEN-3{1'b0}}, 3'd4};
    wire is_rvi_i = !G6LCCfg.RVC || (&instr_i[i][1:0]);
    for (genvar sb = 0; sb < G6LCCfg.VLEN / 8; sb++) begin : gen_ft_b
      logic rvi_b;
      assign rvi_b = is_rvi_i;
      assign slot_fallthrough[i][8*sb +: 8] = rvi_b ? a_p4[8*sb +: 8] : a_p2[8*sb +: 8];
    end
`ifndef G6LC_MUT_FE_FRONTIER_FALLTHROUGH
    for (genvar sb = 0; sb < G6LCCfg.VLEN / 8; sb++) begin : gen_succ_b
      logic is_cf_b;
      assign is_cf_b = (cf_type_i[i] != NoCF);
      assign slot_succ[i][8*sb +: 8] =
          ({8{is_cf_b}}  & predict_address_i[8*sb +: 8]) |
          ({8{~is_cf_b}} & slot_fallthrough[i][8*sb +: 8]);
    end
`else
    assign slot_succ[i] = slot_fallthrough[i];
`endif
    if (i == N - 1) begin : gen_top
      assign last_con[i] = consumed_i[i];
    end else begin : gen_low
      assign last_con[i] = consumed_i[i] && !(|consumed_i[N-1:i+1]);
    end
  end
  assign none_con = !(|consumed_i);

  for (genvar fb = 0; fb < G6LCCfg.VLEN; fb++) begin : gen_frontier_bit
    logic [N:0] col;
    assign col[0] = none_con & resume_pc_i[fb];
    for (genvar i = 0; i < N; i++) begin : gen_c
      assign col[1 + i] = last_con[i] & slot_succ[i][fb];
    end
    assign resume_pc_o[fb] = |col;
  end
endmodule
