// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_net_packet_ram;
  logic clk=0,rst_n=0;
  logic wr=0,rr=0,rv; logic [15:0] wa=0; logic [63:0] wd=0; logic [3:0] wl=0;
  logic [7:0] ra=0; logic rrdy; logic [63:0] rd;
  int errors=0;
  logic [7:0] expmem [0:2047];
  always #5 clk=~clk;

  g6lc_net_packet_ram dut(.clk_i(clk),.rst_ni(rst_n),
    .write_valid_i(wr),.write_byte_addr_i(wa),.write_data_i(wd),.write_len_i(wl),
    .read_valid_i(rr),.read_word_addr_i(ra),.read_ready_o(rrdy),
    .read_valid_o(rv),.read_data_o(rd));

  task automatic write_chunk(input int addr,input int len,input int seed);
    logic [63:0] data;
    begin
      data='0;
      for(int i=0;i<len;i++) begin
        data[i*8 +: 8]=8'(seed+i);
        expmem[addr+i]=8'(seed+i);
      end
      @(negedge clk); wa=16'(addr); wl=4'(len); wd=data; wr=1;
      @(negedge clk); wr=0; wa=0; wl=0; wd=0;
    end
  endtask

  task automatic read_check(input int word);
    logic [63:0] exp;
    begin
      exp='0;
      for(int i=0;i<8;i++) exp[i*8 +: 8]=expmem[word*8+i];
      @(negedge clk); ra=8'(word); rr=1;
      @(negedge clk); rr=0; ra=0; #1;
      if(rv!==1'b1) begin $display("FAIL read valid word %0d",word); errors++; end
      else if(rd!==exp) begin $display("FAIL word %0d got %x exp %x",word,rd,exp); errors++; end
      @(negedge clk);
    end
  endtask

  initial begin
    for(int i=0;i<2048;i++) expmem[i]=8'h0;
    repeat(3) @(negedge clk); rst_n=1;

    // SRAM has no reset contents. Establish a zeroed reference image before
    // the partial-lane checks; valid packet bytes overwrite these zeroes.
    for(int a=0;a<2048;a+=8) write_chunk(a,8,0);

    // Concatenated response chunks are aligned to the source-memory boundary,
    // not to packet-stream word boundaries. The first five-byte chunk followed
    // by eight-byte chunks therefore exercises both same-word and
    // boundary-crossing byte-enable writes.
    write_chunk(0,5,8'h20);
    write_chunk(5,8,8'h30);
    write_chunk(13,8,8'h40);
    write_chunk(21,8,8'h50);
    write_chunk(29,3,8'h60);
    repeat(2) @(negedge clk);
    for(int w=0;w<4;w++) read_check(w);

    // Independently cover an eight-byte chunk starting near the end of one
    // word and crossing into the next.
    write_chunk(507,8,8'ha0);
    repeat(2) @(negedge clk);
    read_check(63);
    read_check(64);

    if(errors==0) $display("PASS tb_g6lc_net_packet_ram");
    else $fatal(1,"FAIL tb_g6lc_net_packet_ram errors=%0d",errors);
    $finish;
  end
endmodule
