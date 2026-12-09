// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Small synchronous FIFO for CAN frame objects. Single-clock,
// asynchronous-active-low reset, one-deep fall-through behavior: the
// head element is continuously presented on data_o and pop advances
// the read side. Behavioral array; depths used here (4-8 frames) do
// not justify an SRAM macro, and the array sits behind the register
// core rather than in a timing-critical path.

module g6lc_can_fifo #(
    parameter int Width = 109,
    parameter int Depth = 4
) (
    input  logic             clk_i,
    input  logic             rst_ni,
    input  logic             push_i,
    input  logic [Width-1:0] push_data_i,
    output logic             full_o,
    input  logic             pop_i,
    output logic [Width-1:0] data_o,
    output logic             empty_o,
    output logic [$clog2(Depth+1)-1:0] count_o
);

  logic [Width-1:0] mem [Depth];
  logic [$clog2(Depth)-1:0] wptr, rptr;
  logic [$clog2(Depth+1)-1:0] cnt;

  assign full_o  = (cnt == Depth[$clog2(Depth+1)-1:0]);
  assign empty_o = (cnt == 0);
  assign data_o  = empty_o ? '0 : mem[rptr];
  assign count_o = cnt;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wptr <= '0; rptr <= '0; cnt <= '0;
    end else begin
      if (push_i && !full_o) begin
        mem[wptr] <= push_data_i;
        wptr <= (wptr == Depth-1) ? '0 : wptr + 1'b1;
      end
      if (pop_i && !empty_o) begin
        rptr <= (rptr == Depth-1) ? '0 : rptr + 1'b1;
      end
      case ({push_i && !full_o, pop_i && !empty_o})
        2'b10: cnt <= cnt + 1'b1;
        2'b01: cnt <= cnt - 1'b1;
        default: cnt <= cnt;
      endcase
    end
  end

endmodule
