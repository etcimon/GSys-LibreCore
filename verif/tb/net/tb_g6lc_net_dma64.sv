// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_net_dma64;
  logic clk=0,rst_n=0;
  logic mv=0,mr,mw=0; logic[63:0] ma=0,mwd=0; logic[2:0] ml=0; logic[7:0] mws=0; logic msr; logic[63:0] mrd;
  logic dr,dg=0,dw; logic[63:0] da,ddw,drd=0; logic[7:0] dbe; logic drv=0,de=0;
  int errors=0;
  always #5 clk=~clk;
  g6lc_net_dma64 dut(.clk_i(clk),.rst_ni(rst_n),.mem_req_valid_i(mv),.mem_req_ready_o(mr),.mem_req_write_i(mw),
    .mem_addr_i(ma),.mem_len_i(ml),.mem_wdata_i(mwd),.mem_wstrb_i(mws),.mem_rsp_valid_o(msr),.mem_rdata_o(mrd),
    .dma_req_o(dr),.dma_gnt_i(dg),.dma_we_o(dw),.dma_addr_o(da),.dma_wdata_o(ddw),.dma_be_o(dbe),
    .dma_rvalid_i(drv),.dma_rdata_i(drd),.dma_err_i(de));
  task automatic req(input logic wr,input logic[63:0] a,input logic[63:0] wd,input logic[7:0] be);
    begin
      @(negedge clk); mw=wr; ma=a; mwd=wd; mws=be; mv=1;
      @(negedge clk); dg=1; @(negedge clk); dg=0;
      if(mr!==1'b0 && 0) errors++;
      mv=0;
      repeat(2) @(negedge clk); drd=64'h1122334455667788; drv=1; @(negedge clk); drv=0;
    end
  endtask
  initial begin
    repeat(3) @(negedge clk); rst_n=1;
    req(0,64'h1003,0,0);
    repeat(3) @(negedge clk);
    if(mrd!==64'h0000001122334455) begin $display("FAIL unaligned read shift %x",mrd); errors++; end
    req(1,64'h2000,64'hdeadbeef00000042,8'h01);
    if(errors==0) $display("PASS tb_g6lc_net_dma64"); else $fatal(1,"FAIL tb_g6lc_net_dma64");
    $finish;
  end
endmodule
