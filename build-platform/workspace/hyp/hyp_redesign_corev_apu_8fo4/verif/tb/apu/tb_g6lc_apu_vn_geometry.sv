// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
module tb_g6lc_apu_vn_geometry #(parameter int unsigned Lanes=8);
  import g6lc_apu_vn_pkg::*;
  bit clk, rst_n, start, ack;
  logic we, done, fault;
  logic [15:0] addr, n;
  logic [31:0] data, words[512];
  apu_vn_op_t op;
  int count;
  always #5 clk = ~clk;
  g6lc_apu_vnrep #(.Enable(1'b1), .ShaderLanes(Lanes)) dut (
    .clk_i(clk),.rst_ni(rst_n),.start_i(start),.op_i(op),.result_i('0),
    .exec_w_i('0),.exec_n_i('0),.rep_null_mask_i('0),.rep_base_i('0),.rep_len_i(16'd512),
    .cs_base_i('0),.cs_re_o(),.cs_addr_o(),.cs_ready_i(1'b0),.cs_rvalid_i(1'b0),
    .cs_rdata_i('0),.cs_err_i(1'b0),.rep_we_o(we),.rep_addr_o(addr),.rep_wdata_o(data),
    .rep_ready_i(1'b1),.rep_done_i(ack),.rep_err_i(1'b0),.busy_o(),.done_o(done),
    .rep_words_o(n),.fault_o(fault));
  always @(posedge clk) begin
    ack <= we;
    if (start) count <= 0;
    if (we) begin
      if (int'(addr) != count || count >= 512) $fatal(1,"noncontiguous reply");
      words[addr[8:0]] <= data;
      count <= count + 1;
    end
  end
  task automatic query(input int st, body, sg, input bit control);
    int base;
    op.cmd_type=APU_VN_TYPE_VK_GET_PHYSICAL_DEVICE_PROPERTIES_2_EXT;
    op.cmd_flags=1; op.pres=1; op.reply_prog=6; op.fault=APU_VN_FAULT_NONE;
    op.chain_n=1; op.chain[0]='1;
    for (int i=0;i<APU_VN_CHAIN_WORDS;i++)
      if (APU_VN_CHAIN[i][31:0]==st && op.chain[0]=='1) op.chain[0]=16'(i);
    start=1; @(negedge clk); start=0;
    repeat(3000) begin @(negedge clk); if(done) break; end
    // Type, ptr, sType, node ptr, node sType, null tail, then node and core bodies.
    base=9+body;
    if(!done || fault || int'(n)!=base+217 || count!=int'(n) || words[6]!==st || words[9+sg]!==Lanes)
      $fatal(1,"bad property reply st=%0d n=%0d count=%0d",st,n,count);
    if(control && (words[10]!==Lanes || words[11]!==256/Lanes)) $fatal(1,"bad subgroup limits");
    if(words[base+136]!==256 || words[base+139]!==256 || words[base+140]!==256 || words[base+141]!==64)
      $fatal(1,"bad workgroup limits");
    @(negedge clk);
  endtask
  initial begin
    repeat(3) @(negedge clk); rst_n=1; @(negedge clk);
    query(APU_VN_STYPE_VK_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES,4,0,0);
    query(APU_VN_STYPE_VK_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_PROPERTIES,4,0,1);
    query(APU_VN_STYPE_VK_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES,29,18,0);
    query(APU_VN_STYPE_VK_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES,48,0,1);
    $display("PASS tb_g6lc_apu_vn_geometry lanes=%0d",Lanes); $finish;
  end
endmodule
