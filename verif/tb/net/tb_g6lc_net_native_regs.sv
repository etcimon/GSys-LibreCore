// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps

module tb_g6lc_net_native_regs;
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  logic req = 1'b0;
  logic we = 1'b0;
  logic [15:0] addr = 16'h0;
  logic [31:0] wdata = 32'h0;
  logic [3:0] wstrb = 4'h0;
  logic [31:0] rdata;
  logic error;
  logic [1:0] link_up = 2'b01;
  logic [1:0] pcs_hi_ber = 2'b01;
  logic [1:0] pma_tx_overflow = 2'b10;
  logic [1:0] pma_tx_underflow = 2'b01;
  logic [1:0] pma_rx_bit_overflow = 2'b10;
  logic [1:0] pma_rx_block_overflow = 2'b01;
  logic [1:0] pma_rx_cc_underflow = 2'b10;
  logic [1:0] tx_beat = 2'b00;
  logic [7:0] tx_bytes = 8'h00;
  logic [1:0] tx_frame = 2'b00;
  logic [1:0] rx_beat = 2'b00;
  logic [7:0] rx_bytes = 8'h00;
  logic [1:0] rx_frame = 2'b00;
  logic [1:0] tx_used_event = 2'b00;
  logic [1:0] rx_used_event = 2'b00;
  integer errors = 0;

  g6lc_net_native_regs #(
    .NumPorts(2), .DataWidth(64), .PhyMode(4), .QueueDepth(256),
    .SpeedMbps(10000), .PortSpeedMbps({224'h0, 32'd1000, 32'h0}),
    .Mtu(1500), .CacheInvalEn(1'b1),
    .MacBase(48'h02_00_00_00_00_01),
    .DeviceFeatures(64'h8000_0101_0001_002b)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b1),
    .req_i(req), .we_i(we), .addr_i(addr), .wdata_i(wdata), .wstrb_i(wstrb),
    .rdata_o(rdata), .error_o(error), .link_up_i(link_up),
    .pcs_hi_ber_i(pcs_hi_ber), .pma_tx_overflow_i(pma_tx_overflow),
    .pma_tx_underflow_i(pma_tx_underflow), .pma_rx_bit_overflow_i(pma_rx_bit_overflow),
    .pma_rx_block_overflow_i(pma_rx_block_overflow),
    .pma_rx_cc_underflow_i(pma_rx_cc_underflow),
    .tx_beat_valid_i(tx_beat), .tx_beat_bytes_i(tx_bytes), .tx_frame_valid_i(tx_frame),
    .rx_beat_valid_i(rx_beat), .rx_beat_bytes_i(rx_bytes), .rx_frame_valid_i(rx_frame),
    .tx_used_event_i(tx_used_event), .rx_used_event_i(rx_used_event)
  );

  task automatic check_read(input logic [15:0] a, input logic [31:0] exp, input string name);
    logic [31:0] got;
    begin
      @(negedge clk);
      addr = a;
      we = 1'b0;
      req = 1'b1;
      #1 got = rdata;
      if (error || got !== exp) begin
        $display("ERROR %s addr=%h got=%h exp=%h error=%b", name, a, got, exp, error);
        errors = errors + 1;
      end
      req = 1'b0;
    end
  endtask

  task automatic used_pulse(input integer port, input logic rx);
    begin
      @(negedge clk);
      if (rx) rx_used_event[port] = 1'b1;
      else tx_used_event[port] = 1'b1;
      @(posedge clk); #1;
      @(negedge clk);
      tx_used_event = 2'b00;
      rx_used_event = 2'b00;
    end
  endtask

  task automatic wire_beat(input integer port, input logic rx, input logic [3:0] len, input logic eof);
    begin
      @(negedge clk);
      if (rx) begin
        rx_beat[port] = 1'b1;
        rx_bytes[port*4 +: 4] = len;
        rx_frame[port] = eof;
      end else begin
        tx_beat[port] = 1'b1;
        tx_bytes[port*4 +: 4] = len;
        tx_frame[port] = eof;
      end
      @(posedge clk); #1;
      @(negedge clk);
      tx_beat = 2'b00;
      tx_frame = 2'b00;
      rx_beat = 2'b00;
      rx_frame = 2'b00;
    end
  endtask

  initial begin
    rst_n = 1'b1;
    #1 rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    check_read(16'hf000, 32'h4736_4e54, "magic");
    check_read(16'hf004, 32'h0440_0201, "geometry");
    check_read(16'hf008, 32'h0000_00ff, "capabilities");
    check_read(16'hf00c, 32'h0000_0001, "link state");
    check_read(16'hf010, 32'd10000, "speed");
    check_read(16'hf014, {16'd1500, 16'd256}, "mtu/queue depth");
    check_read(16'hf018, 32'h0001_002b, "features low");
    check_read(16'hf01c, 32'h8000_0101, "features high");
    check_read(16'hf020, 32'h0000_0001, "MAC low");
    check_read(16'hf024, 32'h0200_0200, "MAC high/virtio stride");

    // Exercise independent TX/RX wire accounting on both ports.
    wire_beat(0, 1'b0, 4'd8, 1'b0);
    wire_beat(0, 1'b0, 4'd8, 1'b0);
    wire_beat(0, 1'b0, 4'd3, 1'b1);
    wire_beat(0, 1'b1, 4'd8, 1'b0);
    wire_beat(0, 1'b1, 4'd2, 1'b1);
    wire_beat(1, 1'b0, 4'd8, 1'b1);
    wire_beat(1, 1'b1, 4'd1, 1'b1);
    used_pulse(0, 1'b0);
    used_pulse(0, 1'b1);
    used_pulse(1, 1'b0);
    used_pulse(1, 1'b1);
    used_pulse(1, 1'b1);

    check_read(16'hf030, 32'd1, "port0 tx used completions");
    check_read(16'hf034, 32'd1, "port0 rx used completions");
    check_read(16'hf038, 32'd1, "port1 tx used completions");
    check_read(16'hf03c, 32'd2, "port1 rx used completions");
    check_read(16'hf100, 32'd1, "port0 tx frames");
    check_read(16'hf104, 32'd1, "port0 rx frames");
    check_read(16'hf108, 32'd19, "port0 tx bytes low");
    check_read(16'hf10c, 32'd0, "port0 tx bytes high");
    check_read(16'hf110, 32'd10, "port0 rx bytes low");
    check_read(16'hf114, 32'd0, "port0 rx bytes high");
    check_read(16'hf118, 32'h0000_002b, "port0 physical status");
    check_read(16'hf11c, 32'd10000, "port0 inherited speed");
    check_read(16'hf138, 32'h0000_0054, "port1 physical status");
    check_read(16'hf13c, 32'd1000, "port1 override speed");
    check_read(16'hf120, 32'd1, "port1 tx frames");
    check_read(16'hf124, 32'd1, "port1 rx frames");
    check_read(16'hf128, 32'd8, "port1 tx bytes low");
    check_read(16'hf130, 32'd1, "port1 rx bytes low");

    // The native control register is writeable: bit zero performs a
    // synchronous statistics reset. Other writes remain errors.
    @(negedge clk);
    addr = 16'hf028;
    wdata = 32'h1;
    wstrb = 4'hf;
    we = 1'b1;
    req = 1'b1;
    #1;
    if (error) begin
      $display("ERROR native statistics control write reported an error");
      errors = errors + 1;
    end
    @(posedge clk); #1;
    @(negedge clk);
    req = 1'b0;
    we = 1'b0;
    check_read(16'hf030, 32'd0, "port0 tx used completions after reset");
    check_read(16'hf03c, 32'd0, "port1 rx used completions after reset");
    check_read(16'hf100, 32'd0, "port0 tx frames after reset");
    check_read(16'hf108, 32'd0, "port0 tx bytes after reset");
    check_read(16'hf120, 32'd0, "port1 tx frames after reset");
    wire_beat(0, 1'b0, 4'd8, 1'b1);
    check_read(16'hf100, 32'd1, "port0 tx frames after new frame");
    check_read(16'hf108, 32'd8, "port0 tx bytes after new frame");

    // Writes outside the control register complete as errors.
    @(negedge clk);
    addr = 16'hf000;
    wdata = 32'hdead_beef;
    wstrb = 4'hf;
    we = 1'b1;
    req = 1'b1;
    #1;
    if (!error) begin
      $display("ERROR native register write did not report an error");
      errors = errors + 1;
    end
    req = 1'b0;
    we = 1'b0;

    if (errors == 0) $display("PASS tb_g6lc_net_native_regs");
    else $display("FAIL tb_g6lc_net_native_regs errors=%0d", errors);
    $finish(errors != 0);
  end
endmodule
