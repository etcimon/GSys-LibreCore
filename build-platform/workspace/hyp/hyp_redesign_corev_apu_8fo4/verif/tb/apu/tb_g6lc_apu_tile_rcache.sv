// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_apu_tile_rcache;
  bit clk, rst_n, flush, fill;
  bit [1:0] pend, wr;
  bit [63:0] a, b, s0, s1;
  wire [1:0] ha, hb;
  wire [63:0] da[2], db[2];
  localparam logic [63:0] Base = 64'h1000, Alias = 64'h80001000;
  localparam logic [63:0] Word = 64'h1122334455667788;
  for (genvar i=0; i<2; i++) begin : g_cache
    g6lc_apu_tile_rcache #(.Entries(8 << i)) dut (
      .clk_i(clk), .rst_ni(rst_n), .flush_i(flush),
      .rd_a_addr_i(a), .rd_a_hit_o(ha[i]), .rd_a_data_o(da[i]),
      .rd_b_addr_i(b), .rd_b_hit_o(hb[i]), .rd_b_data_o(db[i]),
      .fill_valid_i(fill), .fill_addr_i(Base), .fill_data_i(Word),
      .snoop0_pend_i(pend[0]), .snoop0_valid_i(wr[0]), .snoop0_addr_i(s0),
      .snoop0_data_i(64'haa), .snoop0_strb_i(8'h01),
      .snoop1_pend_i(pend[1]), .snoop1_valid_i(wr[1]), .snoop1_addr_i(s1),
      .snoop1_data_i(64'hbb00), .snoop1_strb_i(8'h02));
  end
  task automatic tick;
    #2; clk=1; #2; clk=0; #2;
  endtask
  task automatic check_hits(input bit hit, input logic [63:0] expected);
    #1;
    for (int i=0;i<2;i++) begin
      assert (ha[i] === hit && hb[i] === hit) else $fatal(1,"hit mismatch cache %0d",i);
      if (hit) assert (da[i] === expected && db[i] === expected) else $fatal(1,"data mismatch cache %0d",i);
    end
  endtask
  initial begin
    a=Base; b=Base+4; s0=Alias; s1=Base+4;
    tick(); rst_n=1;
    // A different tag must not discard a simultaneous fill.
    fill=1; pend=1; wr=1; tick(); fill=0; wr=0;
    check_hits(1,Word);
    a=Alias; b=Alias; pend=0; check_hits(0,0);
    a=Base; b=Base+4; pend=2; check_hits(0,0);
    // A matching partial write wins over fill; the other tag is unrelated.
    pend=3; wr=3; fill=1; tick(); fill=0; pend=0; wr=0;
    check_hits(1,64'h112233445566bb88);
    s0=Base; pend=1; check_hits(0,0); wr=1; tick(); pend=0; wr=0;
    check_hits(1,64'h112233445566bbaa);
    // Without a defined order, two matching snoops invalidate.
    pend=3; wr=3; tick(); pend=0; wr=0; check_hits(0,0);
    fill=1; tick(); fill=0; check_hits(1,Word);
    flush=1; check_hits(0,0); tick(); flush=0; check_hits(0,0);
    $display("PASS tb_g6lc_apu_tile_rcache entries=8,16"); $finish;
  end
endmodule
