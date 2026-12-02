`timescale 1ns/1ps
module tb_g6lc_net_loopback;
  logic clk=0,rst_n=0,txv=0,txr,txe=0,rxv,rxr=0,rxl;
  logic [7:0] txd=0,rxd;
  always #5 clk=!clk;
  g6lc_net_loopback #(.Depth(8)) dut(.clk_i(clk),.rst_ni(rst_n),.tx_valid_i(txv),.tx_ready_o(txr),.tx_data_i(txd),.tx_eof_i(txe),.rx_valid_o(rxv),.rx_ready_i(rxr),.rx_data_o(rxd),.rx_last_o(rxl));
  initial begin
    repeat(3) @(posedge clk); rst_n=1;
    @(negedge clk); txv=1; txd=8'h55;
    @(negedge clk); txd=8'hd5; txe=1;
    @(negedge clk); txv=0; txe=0; rxr=1; #1;
    if(!rxv || rxd!=8'h55 || rxl) $fatal(1,"first byte mismatch");
    @(negedge clk); #1; if(!rxv || rxd!=8'hd5 || !rxl) $fatal(1,"last byte mismatch");
    @(negedge clk); #1; if(rxv) $fatal(1,"fifo not empty");
    $display("PASS tb_g6lc_net_loopback"); $finish;
  end
endmodule
