// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Synchronous frame-data FIFO behind the PDK-swappable SRAM boundary. The
// production branch stores data in the two-port tc_sram macro seam. The macro
// read latency is hidden with one-beat readahead so a nonempty stream can be
// popped on consecutive cycles. The behavioral branch is only for simulators
// that cannot elaborate the upstream tc_sram model; integration lint and
// production synthesis use the tc_sram branch by default.

module g6lc_net_sram_fifo #(
    parameter integer Depth = 256,
    parameter integer DataWidth = 64,
    parameter integer PtrW = (Depth > 1) ? $clog2(Depth) : 1
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,

    input  logic                  push_valid_i,
    output logic                  push_ready_o,
    input  logic [DataWidth-1:0]  push_data_i,

    output logic                  pop_valid_o,
    input  logic                  pop_ready_i,
    output logic [DataWidth-1:0]  pop_data_o,

    output logic [PtrW:0]         level_o
);

  logic [PtrW-1:0] wr_ptr_q, prefetch_ptr_q;
  logic [PtrW:0] count_q;
  logic head_valid_q;
  logic [DataWidth-1:0] read_data;

  wire pop_fire = pop_valid_o && pop_ready_i;
  // A simultaneous pop frees a slot even when the FIFO is full. pop_valid_o
  // does not depend on push_ready_o, so this cannot form a valid/ready loop.
  assign push_ready_o = (count_q < (PtrW+1)'(Depth)) || pop_fire;
  wire push_fire = push_valid_i && push_ready_o;

  // Do not read a just-written location in the same edge: a simultaneous
  // write/read collision is outside the portable two-port SRAM contract.
  // Continuous pop/readahead is collision-free because the read targets an
  // already older entry behind the current head.
  wire read_issue = (!head_valid_q && (count_q != '0)) ||
                    (pop_fire && (count_q > (PtrW+1)'(1)));

  assign pop_valid_o = head_valid_q;
  assign pop_data_o = read_data;
  assign level_o = count_q;

  function automatic logic [PtrW-1:0] ptr_inc(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(Depth-1)) return '0;
    return ptr + {{(PtrW-1){1'b0}}, 1'b1};
  endfunction

`ifdef G6LC_NET_SRAM_BEHAVIORAL
  logic [DataWidth-1:0] mem [0:Depth-1];
  logic [DataWidth-1:0] rdata_q;

  always_ff @(posedge clk_i) begin
    if (push_fire) mem[wr_ptr_q] <= push_data_i;
    if (read_issue) rdata_q <= mem[prefetch_ptr_q];
  end

  assign read_data = rdata_q;
`else
  localparam integer BeWidth = (DataWidth + 7) / 8;
  logic [1:0] sram_req, sram_we;
  logic [1:0][PtrW-1:0] sram_addr;
  logic [1:0][DataWidth-1:0] sram_wdata;
  logic [1:0][BeWidth-1:0] sram_be;
  logic [1:0][DataWidth-1:0] sram_rdata;

  always_comb begin
    sram_req = '0;
    sram_we = '0;
    for (int p = 0; p < 2; p++) begin
      sram_addr[p] = '0;
      sram_wdata[p] = '0;
      sram_be[p] = '0;
    end

    sram_req[0] = push_fire;
    sram_we[0] = 1'b1;
    sram_addr[0] = wr_ptr_q;
    sram_wdata[0] = push_data_i;
    sram_be[0] = {BeWidth{1'b1}};

    sram_req[1] = read_issue;
    sram_we[1] = 1'b0;
    sram_addr[1] = prefetch_ptr_q;
  end

  tc_sram #(
    .NumWords(32'(Depth)), .DataWidth(32'(DataWidth)), .ByteWidth(32'd8),
    .NumPorts(32'd2), .Latency(32'd1), .SimInit("none"), .PrintSimCfg(1'b0),
    .ImplKey("g6lc_net_frame_fifo")
  ) i_data_sram (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .req_i(sram_req), .we_i(sram_we), .addr_i(sram_addr),
    .wdata_i(sram_wdata), .be_i(sram_be), .rdata_o(sram_rdata)
  );

  assign read_data = sram_rdata[1];
`endif

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wr_ptr_q <= '0;
      prefetch_ptr_q <= '0;
      count_q <= '0;
      head_valid_q <= 1'b0;
    end else begin
      if (push_fire) wr_ptr_q <= ptr_inc(wr_ptr_q);
      if (read_issue) prefetch_ptr_q <= ptr_inc(prefetch_ptr_q);

      unique case ({push_fire, pop_fire})
        2'b10: count_q <= count_q + {{PtrW{1'b0}}, 1'b1};
        2'b01: count_q <= count_q - {{PtrW{1'b0}}, 1'b1};
        default: count_q <= count_q;
      endcase

      if (read_issue) head_valid_q <= 1'b1;
      else if (pop_fire) head_valid_q <= 1'b0;
    end
  end


  // pragma translate_off
  initial begin
    assert (Depth >= 2 && DataWidth > 0 && DataWidth % 8 == 0)
      else $error("g6lc_net_sram_fifo: invalid geometry");
  end
  always @(posedge clk_i) begin
    if (rst_ni) begin
      assert (32'(count_q) <= Depth && 32'(wr_ptr_q) < Depth &&
              32'(prefetch_ptr_q) < Depth);
      // The portable two-port SRAM contract does not define same-address
      // write/read data. The readahead/ordering rules above must prevent it.
      assert (!(read_issue && push_fire && prefetch_ptr_q == wr_ptr_q));
    end
  end
  // pragma translate_on

endmodule
