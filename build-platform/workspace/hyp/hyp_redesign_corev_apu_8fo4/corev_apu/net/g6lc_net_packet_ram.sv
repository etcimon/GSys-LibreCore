// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Byte-addressable packet buffer behind the PDK-swappable two-port SRAM
// boundary. The write interface accepts one contiguous chunk of one to eight
// bytes in the low lanes of write_data_i. Such a chunk can cross one 64-bit
// word boundary, so both ports are used for the at-most-two byte-enabled
// writes during capture. Queue engines in this controller are
// store-and-forward: capture and emission of a packet do not overlap, which
// leaves port 0 free for synchronous word reads during emission. This module
// intentionally does not provide concurrent read/write packet access.

module g6lc_net_packet_ram #(
    parameter integer ByteDepth = 2048
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    input  logic        write_valid_i,
    input  logic [15:0] write_byte_addr_i,
    input  logic [63:0] write_data_i,
    input  logic [3:0]  write_len_i,

    input  logic        read_valid_i,
    input  logic [7:0]  read_word_addr_i,
    output logic        read_ready_o,
    output logic        read_valid_o,
    output logic [63:0] read_data_o
);

  localparam integer WordDepth = ByteDepth / 8;
  localparam integer PtrW = (WordDepth > 1) ? $clog2(WordDepth) : 1;

  logic [2:0] write_lane;
  logic [3:0] write_len, first_len;
  logic [7:0] word_addr;
  logic       write_fire, second_write;
  logic [63:0] port0_wdata, port1_wdata;
  logic [7:0] port0_be, port1_be;
  logic       read_valid_q;

  assign write_len = (write_len_i == 4'd0) ? 4'd8 : write_len_i;
  assign write_lane = write_byte_addr_i[2:0];
  assign word_addr = 8'(write_byte_addr_i[15:3]);
  assign write_fire = write_valid_i && (write_len != 0) &&
                      (32'(write_byte_addr_i) < ByteDepth);

  always_comb begin
    logic [3:0] space;
    space = 4'd8 - {1'b0, write_lane};
    if (write_len <= space) first_len = write_len;
    else first_len = space;
  end
  assign second_write = write_len > first_len;

  integer wb;
  always_comb begin
    port0_wdata = 64'h0;
    port1_wdata = 64'h0;
    port0_be = 8'h0;
    port1_be = 8'h0;
    for (wb = 0; wb < 8; wb++) begin
      if (wb < 32'(first_len)) begin
        port0_wdata[(write_lane + 3'(wb))*8 +: 8] = write_data_i[wb*8 +: 8];
        port0_be[write_lane + 3'(wb)] = 1'b1;
      end else if (wb < 32'(write_len)) begin
        port1_wdata[(wb - 32'(first_len))*8 +: 8] = write_data_i[wb*8 +: 8];
        port1_be[wb - 32'(first_len)] = 1'b1;
      end
    end
  end

  // No write backpressure exists because the leaf memory-response protocol
  // cannot be backpressured. Two write ports give enough bandwidth for the
  // maximum one boundary-crossing eight-byte response chunk per cycle.
  wire port0_write = write_fire;
  wire port1_write = write_fire && second_write;

  // Reads use port 0. Store-and-forward queue ownership makes read/write
  // overlap impossible; the assertion below keeps that integration contract
  // explicit rather than relying on a non-portable SRAM collision behavior.
  assign read_ready_o = !write_fire;

`ifdef G6LC_NET_SRAM_BEHAVIORAL
  logic [63:0] mem [0:WordDepth-1];
  logic [63:0] read_data_q;

  always_ff @(posedge clk_i) begin
    if (port0_write) begin
      for (int b = 0; b < 8; b++) begin
        if (port0_be[b]) mem[word_addr][b*8 +: 8] <= port0_wdata[b*8 +: 8];
      end
    end
    if (port1_write) begin
      for (int b = 0; b < 8; b++) begin
        if (port1_be[b]) mem[word_addr + 8'd1][b*8 +: 8] <= port1_wdata[b*8 +: 8];
      end
    end
    if (read_valid_i && read_ready_o) read_data_q <= mem[read_word_addr_i[PtrW-1:0]];
  end
  assign read_data_o = read_data_q;
`else
  logic [1:0] sram_req, sram_we;
  logic [1:0][PtrW-1:0] sram_addr;
  logic [1:0][63:0] sram_wdata;
  logic [1:0][7:0] sram_be;
  logic [1:0][63:0] sram_rdata;

  always_comb begin
    sram_req = '0;
    sram_we = '0;
    for (int p = 0; p < 2; p++) begin
      sram_addr[p] = '0;
      sram_wdata[p] = '0;
      sram_be[p] = '0;
    end

    // Port 0 writes the first (possibly partial) word, or reads during the
    // non-overlapping emission phase.
    if (port0_write) begin
      sram_req[0] = 1'b1;
      sram_we[0] = 1'b1;
      sram_addr[0] = word_addr[PtrW-1:0];
      sram_wdata[0] = port0_wdata;
      sram_be[0] = port0_be;
    end else begin
      sram_req[0] = read_valid_i && read_ready_o;
      sram_we[0] = 1'b0;
      sram_addr[0] = read_word_addr_i[PtrW-1:0];
    end

    // Port 1 exists to absorb the second half of a boundary-crossing write
    // chunk in the same response cycle.
    sram_req[1] = port1_write;
    sram_we[1] = 1'b1;
    sram_addr[1] = word_addr[PtrW-1:0] + {{(PtrW-1){1'b0}}, 1'b1};
    sram_wdata[1] = port1_wdata;
    sram_be[1] = port1_be;
  end

  tc_sram #(
    .NumWords(32'(WordDepth)), .DataWidth(32'd64), .ByteWidth(32'd8),
    .NumPorts(32'd2), .Latency(32'd1), .SimInit("none"), .PrintSimCfg(1'b0),
    .ImplKey("g6lc_net_packet_ram")
  ) i_packet_sram (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .req_i(sram_req), .we_i(sram_we), .addr_i(sram_addr),
    .wdata_i(sram_wdata), .be_i(sram_be), .rdata_o(sram_rdata)
  );
  assign read_data_o = sram_rdata[0];
`endif

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) read_valid_q <= 1'b0;
    else read_valid_q <= read_valid_i && read_ready_o;
  end
  assign read_valid_o = read_valid_q;

  // pragma translate_off
  initial begin
    assert (ByteDepth == 2048) else $error("g6lc_net_packet_ram: ByteDepth must currently be 2048");
  end
  always @(posedge clk_i) begin
    if (rst_ni) begin
      assert (!(write_fire && read_valid_i));
      assert (!(port0_write && port1_write && !second_write));
      assert (!port1_write || word_addr != 8'hff);
    end
  end
  // pragma translate_on

endmodule
