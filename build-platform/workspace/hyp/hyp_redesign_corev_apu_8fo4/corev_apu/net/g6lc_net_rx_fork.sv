// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-stream one-to-two receive fork with independent backpressure. The
// input beat is enqueued into both output queues only when both have space;
// each consumer then drains its own copy independently. The small FIFOs break
// the combinational valid/ready loop that a purely wire-level joint-ready
// broadcast would create through the two MAC/virtio receive engines.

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

  localparam logic [PtrW:0] DepthCount = (PtrW+1)'(Depth);

  logic [8:0] a_mem [Depth];
  logic [8:0] b_mem [Depth];
  logic [PtrW-1:0] a_wr_q, a_rd_q, b_wr_q, b_rd_q;
  logic [PtrW:0]   a_cnt_q, b_cnt_q;

  assign s_ready_o = (a_cnt_q != DepthCount) && (b_cnt_q != DepthCount);

  assign a_valid_o = a_cnt_q != '0;
  assign a_data_o  = a_mem[a_rd_q][7:0];
  assign a_last_o  = a_mem[a_rd_q][8];

  assign b_valid_o = b_cnt_q != '0;
  assign b_data_o  = b_mem[b_rd_q][7:0];
  assign b_last_o  = b_mem[b_rd_q][8];

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(Depth - 1)) return '0;
    return ptr + PtrW'(1);
  endfunction

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      a_wr_q  <= '0;
      a_rd_q  <= '0;
      b_wr_q  <= '0;
      b_rd_q  <= '0;
      a_cnt_q <= '0;
      b_cnt_q <= '0;
    end else begin
      if (s_valid_i && s_ready_o) begin
        a_mem[a_wr_q] <= {s_last_i, s_data_i};
        b_mem[b_wr_q] <= {s_last_i, s_data_i};
        a_wr_q <= ptr_next(a_wr_q);
        b_wr_q <= ptr_next(b_wr_q);
      end

      unique case ({s_valid_i && s_ready_o, a_valid_o && a_ready_i})
        2'b10: a_cnt_q <= a_cnt_q + 1'b1;
        2'b01: a_cnt_q <= a_cnt_q - 1'b1;
        default: a_cnt_q <= a_cnt_q;
      endcase
      unique case ({s_valid_i && s_ready_o, b_valid_o && b_ready_i})
        2'b10: b_cnt_q <= b_cnt_q + 1'b1;
        2'b01: b_cnt_q <= b_cnt_q - 1'b1;
        default: b_cnt_q <= b_cnt_q;
      endcase

      if (a_valid_o && a_ready_i) a_rd_q <= ptr_next(a_rd_q);
      if (b_valid_o && b_ready_i) b_rd_q <= ptr_next(b_rd_q);
    end
  end

endmodule
