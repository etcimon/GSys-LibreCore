// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-stream one-to-two receive fork with independent backpressure.

module g6lc_net_rx_fork #(
  parameter int Depth = 32
) (
  input  logic       clk_i,
  input  logic       rst_ni,

  input  logic       s_valid_i,
  output logic       s_ready_o,
  input  logic [7:0] s_data_i,
  input  logic       s_last_i,

  output logic       a_valid_o,
  input  logic       a_ready_i,
  output logic [7:0] a_data_o,
  output logic       a_last_o,

  output logic       b_valid_o,
  input  logic       b_ready_i,
  output logic [7:0] b_data_o,
  output logic       b_last_o
);

  localparam int PtrW = $clog2(Depth);
  localparam logic [PtrW:0] DepthCount   = (PtrW+1)'(Depth);
  localparam logic [PtrW:0] DepthMinus1  = (PtrW+1)'(Depth - 1);

  logic [8:0] a_mem [Depth];
  logic [8:0] b_mem [Depth];
  logic [PtrW-1:0] a_wr_q, a_rd_q, b_wr_q, b_rd_q;
  logic [PtrW:0]   a_cnt_q, b_cnt_q;
  // A134 registered full/non-empty flags: `s_ready_o`, `a_valid_o`, `b_valid_o` start at 0-FO4 flops!
  logic a_full_q, b_full_q, a_nz_q, b_nz_q;

  assign s_ready_o = !a_full_q && !b_full_q;
  assign a_valid_o = a_nz_q;
  assign b_valid_o = b_nz_q;

  // H-PT2 one-hot read gathers (eliminates 4x dynamic-index read penalty on 32x9 array!)
  logic [8:0] a_rd_word, b_rd_word;
  for (genvar bit_i = 0; bit_i < 9; bit_i++) begin : gen_rd_col
    logic [Depth-1:0] ac, bc;
    for (genvar e = 0; e < Depth; e++) begin : gen_e
      assign ac[e] = (a_rd_q == PtrW'(e)) & a_mem[e][bit_i];
      assign bc[e] = (b_rd_q == PtrW'(e)) & b_mem[e][bit_i];
    end
    assign a_rd_word[bit_i] = |ac;
    assign b_rd_word[bit_i] = |bc;
  end
  assign a_data_o = a_rd_word[7:0];
  assign a_last_o = a_rd_word[8];
  assign b_data_o = b_rd_word[7:0];
  assign b_last_o = b_rd_word[8];

  wire push_ev = s_valid_i && s_ready_o;
  wire a_pop   = a_nz_q && a_ready_i;
  wire b_pop   = b_nz_q && b_ready_i;

  wire [PtrW-1:0] a_wr_nxt = (a_wr_q == PtrW'(Depth - 1)) ? '0 : (a_wr_q + PtrW'(1));
  wire [PtrW-1:0] a_rd_nxt = (a_rd_q == PtrW'(Depth - 1)) ? '0 : (a_rd_q + PtrW'(1));
  wire [PtrW-1:0] b_wr_nxt = (b_wr_q == PtrW'(Depth - 1)) ? '0 : (b_wr_q + PtrW'(1));
  wire [PtrW-1:0] b_rd_nxt = (b_rd_q == PtrW'(Depth - 1)) ? '0 : (b_rd_q + PtrW'(1));

  // H-PT2 stationary per-row writes + H-PT1 split Channel A vs Channel B
  for (genvar e = 0; e < Depth; e++) begin : gen_mem_row
    always_ff @(posedge clk_i) begin : p_amem_e
      if (push_ev && (a_wr_q == PtrW'(e))) a_mem[e] <= {s_last_i, s_data_i};
    end
    always_ff @(posedge clk_i) begin : p_bmem_e
      if (push_ev && (b_wr_q == PtrW'(e))) b_mem[e] <= {s_last_i, s_data_i};
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fifo_a
    if (!rst_ni) begin
      a_wr_q <= '0; a_rd_q <= '0; a_cnt_q <= '0;
      a_full_q <= 1'b0; a_nz_q <= 1'b0;
    end else begin
      if (push_ev) a_wr_q <= a_wr_nxt;
      if (a_pop)   a_rd_q <= a_rd_nxt;
      unique case ({push_ev, a_pop})
        2'b10: begin
          a_cnt_q  <= a_cnt_q + 1'b1;
          a_nz_q   <= 1'b1;
          a_full_q <= (a_cnt_q == DepthMinus1);
        end
        2'b01: begin
          a_cnt_q  <= a_cnt_q - 1'b1;
          a_nz_q   <= (a_cnt_q != (PtrW+1)'(1));
          a_full_q <= 1'b0;
        end
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fifo_b
    if (!rst_ni) begin
      b_wr_q <= '0; b_rd_q <= '0; b_cnt_q <= '0;
      b_full_q <= 1'b0; b_nz_q <= 1'b0;
    end else begin
      if (push_ev) b_wr_q <= b_wr_nxt;
      if (b_pop)   b_rd_q <= b_rd_nxt;
      unique case ({push_ev, b_pop})
        2'b10: begin
          b_cnt_q  <= b_cnt_q + 1'b1;
          b_nz_q   <= 1'b1;
          b_full_q <= (b_cnt_q == DepthMinus1);
        end
        2'b01: begin
          b_cnt_q  <= b_cnt_q - 1'b1;
          b_nz_q   <= (b_cnt_q != (PtrW+1)'(1));
          b_full_q <= 1'b0;
        end
        default: ;
      endcase
    end
  end

endmodule
