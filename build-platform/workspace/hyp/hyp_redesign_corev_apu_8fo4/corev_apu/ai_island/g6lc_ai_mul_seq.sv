// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// hyp8 provenance: ai-hyp-r3 + part7o (<13 FO4: H-PT1 split + A134 last_step_q +
// carry-select 32-bit slice adder + A146 byte-sliced enables).
//
// WB-cycle shift-add multiplier (right-shift b, left-shift a, one adder).

module g6lc_ai_mul_seq #(
  parameter int unsigned WA = 32,
  parameter int unsigned WB = 32,
  parameter int unsigned CntW = (WB > 1) ? $clog2(WB + 1) : 1
) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             start_i,
  input  logic [WA-1:0]    a_i,
  input  logic [WB-1:0]    b_i,
  output logic             done_o,
  output logic [WA+WB-1:0] product_o
);
  localparam int unsigned PW = WA + WB;
  localparam int unsigned NS = (PW + 31) / 32;

  logic [PW-1:0]   acc_q, a_ext_q;
  logic [WB-1:0]   b_q;
  logic [CntW-1:0] cnt_q;
  logic            busy_q, last_step_q;

  // Chunked zero-operand detect (<5.5 FO4!)
  localparam int unsigned NA16 = (WA + 15) / 16;
  localparam int unsigned NB16 = (WB + 15) / 16;
  logic [NA16-1:0] a_nz16;
  logic [NB16-1:0] b_nz16;
  for (genvar g = 0; g < NA16; g++) begin : gen_az
    localparam int LO = g * 16;
    localparam int HI = ((LO + 15) < WA) ? (LO + 15) : (WA - 1);
    assign a_nz16[g] = |a_i[HI:LO];
  end
  for (genvar g = 0; g < NB16; g++) begin : gen_bz
    localparam int LO = g * 16;
    localparam int HI = ((LO + 15) < WB) ? (LO + 15) : (WB - 1);
    assign b_nz16[g] = |b_i[HI:LO];
  end
  wire start_zero = !(|a_nz16) || !(|b_nz16);
  wire kick_run   = !busy_q && start_i && !start_zero;
  wire kick_zero  = !busy_q && start_i &&  start_zero;
  wire fin_run    =  busy_q && last_step_q;

  // Carry-select 32-bit segmented `sum_w = acc_q + a_ext_q` (<10 FO4 even for PW=64..128!)
  logic [PW-1:0] sum_w;
  logic [NS-1:0] sl_g, sl_p, sl_cin;
  for (genvar s = 0; s < NS; s++) begin : gen_csa_s
    localparam int LO = s * 32;
    localparam int HI = ((LO + 31) < PW) ? (LO + 31) : (PW - 1);
    localparam int SW = HI - LO + 1;
    wire [SW:0] s0 = {1'b0, acc_q[HI:LO]} + {1'b0, a_ext_q[HI:LO]};
    wire [SW:0] s1 = {1'b0, acc_q[HI:LO]} + {1'b0, a_ext_q[HI:LO]} + (SW+1)'(1);
    assign sl_g[s] = s0[SW];
    assign sl_p[s] = s1[SW] & ~s0[SW];
    if (s == 0) begin : g_c0
      assign sl_cin[0] = 1'b0;
    end else begin : g_cn
      assign sl_cin[s] = sl_g[s-1] | (sl_p[s-1] & sl_cin[s-1]);
    end
    assign sum_w[HI:LO] = sl_cin[s] ? s1[SW-1:0] : s0[SW-1:0];
  end

  // Domain 1: narrow control FSM + A134 `last_step_q` companion
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctrl
    if (!rst_ni) begin
      busy_q      <= 1'b0;
      cnt_q       <= '0;
      last_step_q <= 1'b0;
      done_o      <= 1'b0;
    end else begin
      done_o <= fin_run || kick_zero;
      if (busy_q) begin
        cnt_q <= cnt_q + CntW'(1);
        if (last_step_q) begin
          busy_q      <= 1'b0;
          last_step_q <= 1'b0;
        end else begin
          last_step_q <= (WB <= 2) ? 1'b1 : (cnt_q == CntW'(WB - 2));
        end
      end else if (kick_run) begin
        busy_q      <= 1'b1;
        cnt_q       <= '0;
        last_step_q <= (WB == 1);
      end
    end
  end

  // Domain 2: shift registers `a_ext_q` & `b_q` (byte-sliced enables!)
  wire [PW-1:0] a_init_w = PW'(a_i);
  wire [PW-1:0] a_shl1_w = {a_ext_q[PW-2:0], 1'b0};
  for (genvar bg = 0; bg < (PW + 7) / 8; bg++) begin : gen_sh_a
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < PW) ? (LO + 7) : (PW - 1);
    logic by_b, kr_b;
    assign by_b = busy_q;
    assign kr_b = kick_run;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ae
      if (!rst_ni)   a_ext_q[HI:LO] <= '0;
      else if (by_b) a_ext_q[HI:LO] <= a_shl1_w[HI:LO];
      else if (kr_b) a_ext_q[HI:LO] <= a_init_w[HI:LO];
    end
  end

  wire [WB-1:0] b_shr1_w = (WB > 1) ? {1'b0, b_q[WB-1:1]} : '0;
  for (genvar bg = 0; bg < (WB + 7) / 8; bg++) begin : gen_sh_b
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < WB) ? (LO + 7) : (WB - 1);
    logic by_b, kr_b;
    assign by_b = busy_q;
    assign kr_b = kick_run;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_bq
      if (!rst_ni)   b_q[HI:LO] <= '0;
      else if (by_b) b_q[HI:LO] <= b_shr1_w[HI:LO];
      else if (kr_b) b_q[HI:LO] <= b_i[HI:LO];
    end
  end

  // Domain 3: byte-sliced `acc_q` and `product_o`
  wire acc_add_ev = busy_q && b_q[0];
  wire prod_clr   = !busy_q && start_i;
  for (genvar bg = 0; bg < (PW + 7) / 8; bg++) begin : gen_acc_prod
    localparam int LO = bg * 8;
    localparam int HI = ((LO + 7) < PW) ? (LO + 7) : (PW - 1);
    logic aa_b, kr_b, fr_b, pc_b, b0_b;
    assign aa_b = acc_add_ev;
    assign kr_b = kick_run;
    assign fr_b = fin_run;
    assign pc_b = prod_clr;
    assign b0_b = b_q[0];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ac
      if (!rst_ni)   acc_q[HI:LO] <= '0;
      else if (aa_b) acc_q[HI:LO] <= sum_w[HI:LO];
      else if (kr_b) acc_q[HI:LO] <= '0;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pr
      if (!rst_ni)   product_o[HI:LO] <= '0;
      else if (fr_b) product_o[HI:LO] <= b0_b ? sum_w[HI:LO] : acc_q[HI:LO];
      else if (pc_b) product_o[HI:LO] <= '0;
    end
  end

endmodule
