`timescale 1ns/1ps
module tb_dpsf_debug;
  localparam int NC=3, NE=8, CW=2;
  logic clk=0,rst_n=0,alloc_valid=0,lookup_valid=0;
  logic [63:0] alloc_addr=0,lookup_addr=0;
  logic [CW-1:0] alloc_core=0;
  logic alloc_ready,lookup_ready,result_valid,ready;
  logic [NC-1:0] present;
  g6lc_ooo_snoop_filter #(.NR_CORES(NC),.NR_ENTRIES(NE),.LINE_BYTES(16)) dut(
    .clk_i(clk),.rst_ni(rst_n),.alloc_valid_i(alloc_valid),.alloc_addr_i(alloc_addr),
    .alloc_core_i(alloc_core),.alloc_ready_o(alloc_ready),.lookup_valid_i(lookup_valid),
    .lookup_addr_i(lookup_addr),.lookup_ready_o(lookup_ready),.result_valid_o(result_valid),
    .present_o(present),.ready_o(ready));
  task tick; #2 clk=1; #2 clk=0; #2; endtask
  task show(input string tag);
    $display("%s t=%0t ready=%b rv=%b present=%b mem0=%h mem1=%h rd0=%h req=%b we=%b addr0=%h addr1=%h be1=%b fwd=%b/%0d",
      tag,$time,ready,result_valid,present,dut.i_presence.sram[0],dut.i_presence.sram[1],dut.read_data[0],dut.request,dut.write_enable,dut.address[0],dut.address[1],dut.byte_enable[1],dut.fwd_valid_q,dut.fwd_core_q);
  endtask
  initial begin
    tick(); rst_n=1;
    repeat(NE) tick();
    show("init");
    alloc_valid=1; alloc_addr=64'h1000; alloc_core=0; tick(); alloc_valid=0; show("alloc0");
    alloc_valid=1; alloc_addr=64'h1010; alloc_core=2;
    lookup_valid=1; lookup_addr=64'h1000;
    #1 show("simul-before");
    tick(); show("simul-after");
    lookup_valid=0; alloc_valid=0;
    lookup_valid=1; lookup_addr=64'h1010;
    #1 show("q1-before");
    tick(); show("q1-after");
    $finish;
  end
endmodule
