`timescale 1ns/1ps
module tb_g6lc_net_inval_join;
  logic clk=0,rst_n=0;
  logic av=0,ar,ad,bv=0,br,bd,cv,cr=0,cd=0;
  logic [63:0] aa=0,ba=0,ca;
  always #5 clk=!clk;
  g6lc_net_inval_join dut(.clk_i(clk),.rst_ni(rst_n),
    .a_valid_i(av),.a_addr_i(aa),.a_ready_o(ar),.a_done_o(ad),
    .b_valid_i(bv),.b_addr_i(ba),.b_ready_o(br),.b_done_o(bd),
    .c_valid_o(cv),.c_addr_o(ca),.c_ready_i(cr),.c_done_i(cd));
  initial begin
    repeat(3) @(posedge clk); rst_n=1;
    // B wins first after reset/turn initialization when both request.
    @(negedge clk); av=1; bv=1; aa=64'h1000; ba=64'h2000; cr=1; #1;
    if(!cv || ca!=64'h1000 || !ar || br) $fatal(1,"first select wrong cv=%b ca=%h ar=%b br=%b",cv,ca,ar,br);
    @(posedge clk);
    @(negedge clk); av=0; bv=0; #1;
    if(cv) $fatal(1,"valid retained while owner waits");
    cd=1; #1;
    if(!ad || bd) $fatal(1,"A completion wrong ad=%b bd=%b",ad,bd);
    @(posedge clk); #1; cd=0;
    // After ownership clears, B can be accepted and complete same cycle.
    @(negedge clk); bv=1; ba=64'h3000; cd=1; #1;
    if(!cv || ca!=64'h3000 || !br || !bd) $fatal(1,"B same-cycle accept/done wrong");
    @(posedge clk); #1; bv=0; cd=0;
    $display("PASS tb_g6lc_net_inval_join"); $finish;
  end
endmodule
