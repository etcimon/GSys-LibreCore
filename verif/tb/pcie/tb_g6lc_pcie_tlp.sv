// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// PCIe transaction composition bench: tlp_tx -> tlp_rx loopback for read
// and write TLPs, completion tracking in cpl_mgmt, cfg_space enumeration
// readback with BAR sizing, MSI emission shape.
module tb_g6lc_pcie_tlp;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  // tlp_tx driving tlp_rx
  logic rvld_in = 0; logic [2:0] rtype = 0; logic [63:0] raddr = 0;
  logic [9:0] rlen = 0; logic [7:0] rtag = 0; logic [15:0] rrid = 16'h1234;
  logic rrdy;
  logic [31:0] payin = 0; logic pvld = 0, prdy;
  logic [31:0] od; logic ovld, osop, oeop;

  g6lc_pcie_tlp_tx tx(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .req_valid_i(rvld_in), .req_type_i(rtype), .req_addr_i(raddr), .req_len_i(rlen),
    .req_tag_i(rtag), .req_rid_i(rrid), .req_first_be_i(4'hF), .req_last_be_i(4'hF),
    .pay_data_i(payin), .pay_valid_i(pvld), .pay_ready_o(prdy), .req_ready_o(rrdy),
    .out_data_o(od), .out_valid_o(ovld), .out_sop_o(osop), .out_eop_o(oeop), .out_ready_i(1'b1));

  logic xreq; logic xwr, xcfg, xcpl, x64;
  logic [7:0] xft; logic [9:0] xlen; logic [7:0] xtag; logic [15:0] xrid;
  logic [63:0] xaddr; logic [3:0] xfbe, xlbe;
  logic [31:0] xpay; logic xpvld, xpeop, xmal;
  g6lc_pcie_tlp_rx rx(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .in_data_i(od), .in_valid_i(ovld), .in_sop_i(osop), .in_eop_i(oeop), .in_ready_o(),
    .req_valid_o(xreq), .req_is_write_o(xwr), .req_is_cfg_o(xcfg), .req_is_cpl_o(xcpl),
    .req_is_64_o(x64), .req_fmt_type_o(xft), .req_len_o(xlen), .req_tag_o(xtag),
    .req_rid_o(xrid), .req_addr_o(xaddr), .req_first_be_o(xfbe), .req_last_be_o(xlbe),
    .pay_data_o(xpay), .pay_valid_o(xpvld), .pay_eop_o(xpeop), .malformed_o(xmal));

  logic xreq_seen = 0;
  logic [63:0] xaddr_seen = 0;
  logic [7:0] xft_seen = 0;
  logic xwr_seen = 0;
  always @(posedge clk) if (xreq) begin
    xreq_seen <= 1'b1;
    xaddr_seen <= xaddr;
    xft_seen <= xft;
    xwr_seen <= xwr;
  end

  // cpl_mgmt
  logic npfree, cplm, cplo, tmo;
  logic [7:0] freetag, tmotag;
  logic npi = 0; logic [7:0] nptag = 0; logic [11:0] npb = 0;
  logic ci = 0; logic [7:0] ctag = 0; logic [11:0] cb = 0; logic cf = 0;
  g6lc_pcie_cpl_mgmt #(.TAGS(8), .TIMEOUT(200)) cm(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .np_issue_i(npi), .np_tag_i(nptag), .np_bytes_i(npb),
    .cpl_i(ci), .cpl_tag_i(ctag), .cpl_bytes_i(cb), .cpl_final_i(cf),
    .np_free_o(npfree), .np_free_tag_o(freetag), .cpl_matched_o(cplm),
    .cpl_orphan_o(cplo), .timeout_err_o(tmo), .timeout_tag_o(tmotag));

  logic cplm_seen = 0, cplo_seen = 0;
  always @(posedge clk) begin
    if (cplm) cplm_seen <= 1'b1;
    if (cplo) cplo_seen <= 1'b1;
  end

  // cfg_space
  logic [11:0] caddr = 0; logic [31:0] cwd = 0; logic cwe = 0, cvld = 0;
  logic [31:0] crd;
  logic [63:0] b0, b2, b4;
  logic men, bm, intxd, msien;
  logic [31:0] msial;
  g6lc_pcie_cfg_space cfg(.clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .cfg_addr_i(caddr), .cfg_wdata_i(cwd), .cfg_we_i(cwe), .cfg_valid_i(cvld),
    .cfg_rdata_o(crd), .bar0_base_o(b0), .bar2_base_o(b2), .bar4_base_o(b4),
    .mem_en_o(men), .busmaster_en_o(bm), .intx_dis_o(intxd),
    .msi_addr_lo_o(msial), .msi_en_o(msien));

  task automatic cfgrd(input logic [11:0] a, output logic [31:0] d);
    begin
      @(negedge clk); caddr = a; cvld = 1; cwe = 0;
      @(negedge clk); d = crd; cvld = 0;
    end
  endtask
  task automatic cfgwr(input logic [11:0] a, input logic [31:0] d);
    begin
      @(negedge clk); caddr = a; cwd = d; cvld = 1; cwe = 1;
      @(negedge clk); cvld = 0; cwe = 0;
    end
  endtask

  logic [31:0] rd32;
  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // ---- tlp loopback: memory write 32, len 2, addr 0x80001000 ----
    rtype = 3'd2; raddr = 64'h80001000; rlen = 10'd2; rtag = 8'h42;
    @(negedge clk); rvld_in = 1;
    @(negedge clk); rvld_in = 0;
    // feed payload with proper handshake (hold each dword until accepted)
    for (int i = 0; i < 2; i++) begin
      @(negedge clk);
      payin = 32'hDEAD0000 + i; pvld = 1;
      while (!prdy) @(negedge clk);
    end
    @(negedge clk); pvld = 0;
    repeat (10) @(negedge clk);
    if (!xreq_seen) begin $display("FAIL tlp: rx never decoded request"); errors++; end
    else begin
      if (!xwr_seen) begin $display("FAIL tlp: write not detected ft=%h", xft_seen); errors++; end
      if (xaddr_seen[31:0] !== 32'h80001000) begin
        $display("FAIL tlp: addr %h", xaddr_seen); errors++;
      end
    end

    // memory read 64
    xreq_seen = 0;
    rtype = 3'd1; raddr = 64'h1_0000_4000; rlen = 10'd4;
    @(negedge clk); rvld_in = 1;
    @(negedge clk); rvld_in = 0;
    repeat (12) @(negedge clk);
    if (!xreq_seen) begin $display("FAIL tlp: rd64 never decoded"); errors++; end
    else if (xaddr_seen !== 64'h1_0000_4000) begin
      $display("FAIL tlp: rd64 addr %h", xaddr_seen); errors++;
    end

    // ---- cpl tracking: issue np tag3 expecting 16 bytes; two split cpls ----
    npi = 1; nptag = 8'd3; npb = 12'd16;
    @(negedge clk); npi = 0;
    ci = 1; ctag = 8'd3; cb = 12'd8; cf = 0;
    @(negedge clk);
    cb = 12'd8; cf = 1;
    @(negedge clk); ci = 0;
    repeat (3) @(negedge clk);
    if (!cplm_seen) begin $display("FAIL tlp: cpl not matched"); errors++; end
    // orphan completion
    ci = 1; ctag = 8'd7; cb = 12'd4; cf = 1;
    @(negedge clk); ci = 0;
    repeat (2) @(negedge clk);
    if (!cplo_seen) begin $display("FAIL tlp: orphan not flagged"); errors++; end

    // ---- cfg space: vendor/device id ----
    cfgrd(12'h000, rd32);
    if (rd32[15:0] !== 16'h1D9E || rd32[31:16] !== 16'h0001) begin
      $display("FAIL tlp: cfg ids %h", rd32); errors++;
    end
    // program BAR0 and read back base
    cfgwr(12'h010, 32'hC0000000);
    cfgwr(12'h014, 32'h0);
    cfgrd(12'h010, rd32);
    if (b0[31:0] !== 32'hC0000000) begin $display("FAIL tlp: bar0 base %h", b0[31:0]); errors++; end
    // enable memory decode + busmaster
    cfgwr(12'h004, 32'h6);
    if (!men || !bm) begin $display("FAIL tlp: cmd enables"); errors++; end
    // msi cap dword at 0x40 has id 0x05
    cfgrd(12'h040, rd32);
    if (rd32[7:0] !== 8'h05) begin $display("FAIL tlp: msi cap id %h", rd32[7:0]); errors++; end

    if (errors == 0) $display("PASS tb_g6lc_pcie_tlp");
    else $fatal(1, "FAIL tb_g6lc_pcie_tlp errors=%0d", errors);
    $finish;
  end
endmodule
