// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Small synchronous FIFO for CAN frame objects (hyp8 8-FO4 redesign: Rank-0).
// Adds A134 registered empty_q / full_q companion flags and isolates memory,
// pointer, and count always_ff domains (H-PT1 / A134).

module g6lc_can_fifo #(
    parameter int Width = 109,
    parameter int Depth = 4
) (
    input  logic                       clk_i,
    input  logic                       rst_ni,
    input  logic                       push_i,
    input  logic [Width-1:0]           push_data_i,
    output logic                       full_o,
    input  logic                       pop_i,
    output logic [Width-1:0]           data_o,
    output logic                       empty_o,
    output logic [$clog2(Depth+1)-1:0] count_o
);

  localparam int PTR_W = $clog2(Depth);
  localparam int CNT_W = $clog2(Depth+1);

  logic [Width-1:0] mem [Depth];
  logic [PTR_W-1:0] wptr, rptr;
  logic [CNT_W-1:0] cnt;
  logic             full_q, empty_q;

  assign full_o  = full_q;
  assign empty_o = empty_q;
  assign data_o  = empty_q ? '0 : mem[rptr];
  assign count_o = cnt;

  wire do_push = push_i && !full_q;
  wire do_pop  = pop_i  && !empty_q;
  wire [CNT_W-1:0] cnt_next = (do_push && !do_pop) ? (cnt + CNT_W'(1)) :
                              (!do_push && do_pop) ? (cnt - CNT_W'(1)) : cnt;

  // Domain 1: Write-port memory
  always_ff @(posedge clk_i) begin : p_mem
    if (do_push) mem[wptr] <= push_data_i;
  end

  // Domain 2: Write/read pointers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptrs
    if (!rst_ni) begin
      wptr <= '0;
      rptr <= '0;
    end else begin
      if (do_push) wptr <= (wptr == PTR_W'(Depth-1)) ? '0 : (wptr + PTR_W'(1));
      if (do_pop)  rptr <= (rptr == PTR_W'(Depth-1)) ? '0 : (rptr + PTR_W'(1));
    end
  end

  // Domain 3: Count & A134 companion flags
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cnt
    if (!rst_ni) begin
      cnt     <= '0;
      empty_q <= 1'b1;
      full_q  <= 1'b0;
    end else if (do_push ^ do_pop) begin
      cnt     <= cnt_next;
      empty_q <= (cnt_next == '0);
      full_q  <= (cnt_next == CNT_W'(Depth));
    end
  end

endmodule
