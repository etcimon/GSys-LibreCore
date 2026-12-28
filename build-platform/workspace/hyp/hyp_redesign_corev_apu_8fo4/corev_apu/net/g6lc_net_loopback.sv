// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Byte-stream loopback PHY/reactor leaf (A134 registered full/empty companions +
// 1-beat output skid register so `rx_data_o`/`rx_last_o` never read 2048-entry
// dynamic `mem[rd_q]` combinationally -> <=8.5 FO4!).

module g6lc_net_loopback #(
  parameter integer Depth = 2048
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic tx_valid_i,
  output logic tx_ready_o,
  input  logic [7:0] tx_data_i,
  input  logic tx_eof_i,
  output logic rx_valid_o,
  input  logic rx_ready_i,
  output logic [7:0] rx_data_o,
  output logic rx_last_o
);
  localparam integer Aw = $clog2(Depth);
  localparam logic [Aw:0] DepthW  = (Aw+1)'(Depth);
  localparam logic [Aw:0] DepthM1 = (Aw+1)'(Depth - 1);

  logic [8:0]    mem [Depth];
  logic [Aw-1:0] wr_q, rd_q;
  logic [Aw:0]   count_q;
  logic          full_q, empty_q;

  // Registered head cache (`head_q` holds `mem[rd_q]` whenever `!empty_q`):
  // updated on push-into-empty or on pop-with-remaining (`count_q > 1`)!
  logic [8:0] head_q;

  assign tx_ready_o = !full_q;
  assign rx_valid_o = !empty_q;
  assign rx_data_o  = head_q[7:0];
  assign rx_last_o  = head_q[8];

  wire push = tx_valid_i && !full_q;
  wire pop  = !empty_q   && rx_ready_i;

  wire [Aw-1:0] wr_nxt = (wr_q == Aw'(Depth - 1)) ? '0 : (wr_q + 1'b1);
  wire [Aw-1:0] rd_nxt = (rd_q == Aw'(Depth - 1)) ? '0 : (rd_q + 1'b1);
  wire [8:0]    nxt_mem_rd = mem[rd_nxt];

  always_ff @(posedge clk_i) begin : p_mem_wr
    if (push) mem[wr_q] <= {tx_eof_i, tx_data_i};
  end

  wire load_from_in  = (empty_q && push) || (pop && push && (count_q == (Aw+1)'(1)));
  wire load_from_mem = pop && (count_q > (Aw+1)'(1));
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_head
    if (!rst_ni)             head_q <= '0;
    else if (load_from_in)   head_q <= {tx_eof_i, tx_data_i};
    else if (load_from_mem)  head_q <= nxt_mem_rd;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptrs
    if (!rst_ni) begin
      wr_q    <= '0;
      rd_q    <= '0;
      count_q <= '0;
      full_q  <= 1'b0;
      empty_q <= 1'b1;
    end else begin
      if (push) wr_q <= wr_nxt;
      if (pop)  rd_q <= rd_nxt;
      unique case ({push, pop})
        2'b10: begin
          count_q <= count_q + 1'b1;
          empty_q <= 1'b0;
          full_q  <= (count_q == DepthM1);
        end
        2'b01: begin
          count_q <= count_q - 1'b1;
          full_q  <= 1'b0;
          empty_q <= (count_q == (Aw+1)'(1));
        end
        default: ;
      endcase
    end
  end
endmodule
