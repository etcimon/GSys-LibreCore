// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Directed pipelined-read test for the network exact-length to 64-bit DMA
// adapter. Four reads must be accepted before the first downstream response;
// their unaligned shifts and response order must remain correct. A following
// write must not be accepted until the read pipeline has drained.

module tb_g6lc_net_dma_pipe;
  logic clk=0, rst_n=0;
  logic mv=0, mr, mw=0;
  logic [63:0] ma=0, mwd=0, mrd;
  logic [2:0] ml=0;
  logic [7:0] mws=0;
  logic msr;
  logic dr, dg=1, dw, drv=0, de=0;
  logic [63:0] da, ddw, drd=0;
  logic [7:0] dbe;
  int errors=0;
  int accepts=0;
  int rsps=0;
  int write_accepts=0;
  logic [63:0] exp_data [0:3];

  always #5 clk=~clk;

  g6lc_net_dma64 #(.ReadDepth(8)) dut(
    .clk_i(clk), .rst_ni(rst_n),
    .mem_req_valid_i(mv), .mem_req_ready_o(mr), .mem_req_write_i(mw),
    .mem_addr_i(ma), .mem_len_i(ml), .mem_wdata_i(mwd), .mem_wstrb_i(mws),
    .mem_rsp_valid_o(msr), .mem_rdata_o(mrd),
    .dma_req_o(dr), .dma_gnt_i(dg), .dma_we_o(dw), .dma_addr_o(da),
    .dma_wdata_o(ddw), .dma_be_o(dbe),
    .dma_rvalid_i(drv), .dma_rdata_i(drd), .dma_err_i(de)
  );

  always @(posedge clk) begin
    if (rst_n && mv && mr) begin accepts++; if (mw) write_accepts++; end
    if (rst_n && msr) begin
      if (rsps < 4 && mrd !== exp_data[rsps]) begin
        $display("FAIL response %0d got %x expected %x", rsps, mrd, exp_data[rsps]); errors++;
      end
      rsps++;
    end
  end

  task automatic send_read(input logic [63:0] a);
    begin
      @(negedge clk); mw=0; ma=a; mv=1;
      while (!mr) @(negedge clk);
      @(negedge clk); mv=0;
    end
  endtask

  task automatic respond(input logic [63:0] data);
    begin
      @(negedge clk); drd=data; drv=1;
      @(negedge clk); drv=0;
    end
  endtask

  initial begin
    exp_data[0]=64'h0000001122334455;
    exp_data[1]=64'h8877665544332211;
    exp_data[2]=64'h0000aabbccddeeff;
    exp_data[3]=64'h0123456789abcdef;
    repeat(3) @(negedge clk); rst_n=1;

    // Four independent reads are accepted on consecutive cycles with no
    // intervening response. Addresses change just after each posedge sample.
    @(negedge clk); mw=0; ma=64'h1003; mv=1;
    @(negedge clk); ma=64'h1010;
    @(negedge clk); ma=64'h1022;
    @(negedge clk); ma=64'h1030;
    @(negedge clk); mv=0;
    if (accepts != 4) begin
      $display("FAIL expected four pipelined accepts, got %0d", accepts); errors++;
    end
    if (rsps != 0) begin
      $display("FAIL response arrived before downstream data"); errors++;
    end

    respond(64'h1122334455667788);
    respond(64'h8877665544332211);
    respond(64'haabbccddeeff0000);
    respond(64'h0123456789abcdef);
    repeat(2) @(negedge clk);
    if (rsps != 4) begin
      $display("FAIL expected four responses, got %0d", rsps); errors++;
    end
    // rsps=5 after the write-ordering read below; the serialized write
    // completion adds one explicit zero-length write response.

    // A write presented while reads are outstanding must wait for the drain.
    send_read(64'h1040);
    @(negedge clk); mw=1; ma=64'h2000; mwd=64'hdeadbeef; mws=8'hff; mv=1;
    @(negedge clk);
    if (mr) begin
      $display("FAIL write accepted while read response was outstanding"); errors++;
    end
    respond(64'h5555555555555555);
    while (write_accepts == 0) @(negedge clk);
    @(negedge clk); mv=0;
    respond(64'h0);

    repeat(3) @(negedge clk);
    if (rsps != 6) begin
      $display("FAIL expected explicit write completion response, rsps=%0d", rsps); errors++;
    end
    if (errors == 0) $display("PASS tb_g6lc_net_dma_pipe");
    else $fatal(1, "FAIL tb_g6lc_net_dma_pipe");
    $finish;
  end
endmodule
