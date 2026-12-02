`timescale 1ns/1ps
module tb_g6lc_net_port_mem_arb;
  logic clk=0,rst_n=0;
  logic [1:0] rv=0,rr,rw,rsv;
  logic [127:0] addr=0,wd=0,rsd;
  logic [5:0] len=0;
  logic [15:0] ws=0;
  logic mrv,mrr,mrw,msrv=0;
  logic [63:0] ma,mwd,mrd=0;
  logic [2:0] ml;
  logic [7:0] mws;
  always #5 clk=!clk;
  g6lc_net_port_mem_arb #(.NumPorts(2)) dut(
    .clk_i(clk),.rst_ni(rst_n),.req_valid_i(rv),.req_ready_o(rr),.req_write_i(rw),
    .addr_i(addr),.len_i(len),.wdata_i(wd),.wstrb_i(ws),.rsp_valid_o(rsv),.rsp_data_o(rsd),
    .mem_req_valid_o(mrv),.mem_req_ready_i(mrr),.mem_req_write_o(mrw),.mem_addr_o(ma),
    .mem_len_o(ml),.mem_wdata_o(mwd),.mem_wstrb_o(mws),.mem_rsp_valid_i(msrv),.mem_rdata_i(mrd));
  assign mrr=1'b1;
  initial begin
    repeat(3) @(posedge clk); rst_n=1;
    @(negedge clk);
    rv=2'b11; rw=2'b00; addr[63:0]=64'h1000; addr[127:64]=64'h2000; #1;
    if(!mrv || ma!=64'h1000 || rr!=2'b01) $fatal(1,"port0 read not offered rr=%b ma=%h",rr,ma);
    @(posedge clk);
    @(negedge clk); rv=2'b10; msrv=1; mrd=64'habc; #1;
    if(!rsv[0] || rsd[63:0]!=64'habc) $fatal(1,"port0 response wrong rsv=%b",rsv);
    @(posedge clk); #1; msrv=0;
    if(!mrv || ma!=64'h2000 || rr!=2'b10) $fatal(1,"port1 read not second rr=%b ma=%h",rr,ma);
    @(posedge clk);
    @(negedge clk); msrv=1; mrd=64'hdef; #1;
    if(!rsv[1] || rsd[127:64]!=64'hdef) $fatal(1,"port1 response wrong rsv=%b",rsv);
    @(posedge clk); #1; msrv=0;

    // A serialized downstream write completion is routed back to the owning
    // port rather than being treated as a read response or dropped.
    @(negedge clk); rv=2'b10; rw=2'b10; addr[127:64]=64'h4000; #1;
    if(!mrv || !mrw || ma!=64'h4000 || rr!=2'b10) $fatal(1,"port1 write not offered rr=%b ma=%h",rr,ma);
    @(posedge clk);
    @(negedge clk); rv=2'b00; rw=2'b00; msrv=1; mrd=64'h0; #1;
    if(!rsv[1]) $fatal(1,"port1 write completion not routed rsv=%b",rsv);
    @(posedge clk); #1; msrv=0;

    // Back-to-back writes from both ports can be outstanding. Their in-order
    // completion responses must follow the owner FIFO rather than overwriting
    // a single pending owner.
    @(negedge clk); rv=2'b11; rw=2'b11; addr[63:0]=64'h5000; addr[127:64]=64'h6000; #1;
    if(!mrv || !mrw || ma!=64'h5000 || rr!=2'b01) $fatal(1,"port0 pipelined write not offered rr=%b ma=%h",rr,ma);
    @(posedge clk);
    @(negedge clk); #1;
    if(!mrv || !mrw || ma!=64'h6000 || rr!=2'b10) $fatal(1,"port1 pipelined write not offered rr=%b ma=%h",rr,ma);
    @(posedge clk);
    @(negedge clk); rv=2'b00; rw=2'b00; msrv=1; #1;
    if(!rsv[0] || rsv[1]) $fatal(1,"first pipelined write completion routed wrong rsv=%b",rsv);
    @(posedge clk);
    @(negedge clk); #1;
    if(!rsv[1] || rsv[0]) $fatal(1,"second pipelined write completion routed wrong rsv=%b",rsv);
    @(posedge clk); #1; msrv=0;
    $display("PASS tb_g6lc_net_port_mem_arb"); $finish;
  end
endmodule
