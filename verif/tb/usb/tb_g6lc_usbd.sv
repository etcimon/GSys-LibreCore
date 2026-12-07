// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// USB device leaf bench: regs readback + SetAddress capture, ep0 setup
// decode for the enumeration minimum, xfer OUT/IN byte streaming.
module tb_g6lc_usbd;
  logic clk = 0; logic rst_n = 0; int errors = 0;
  always #5 clk = ~clk;

  // regs
  logic [7:0] raddr = 0; logic [31:0] rwd = 0; logic rwe = 0, rvld = 0;
  logic [31:0] rrd;
  logic runstop, conn; logic [6:0] devaddr; logic [4:0] epen;
  logic setaddr_s; logic [6:0] addrval_s; logic cfgd = 0;
  g6lc_usbd_regs #(.NUM_EPS(4)) regs(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .reg_addr_i(raddr), .reg_wdata_i(rwd), .reg_we_i(rwe), .reg_valid_i(rvld),
    .reg_rdata_o(rrd), .run_stop_o(runstop), .connect_o(conn), .dev_addr_o(devaddr),
    .ep_enable_o(epen), .attach_i(1'b1), .set_addr_i(setaddr_s),
    .set_addr_val_i(addrval_s), .configured_i(cfgd));

  // ep0
  logic [7:0] sd = 0; logic svld = 0, sstart = 0;
  logic sdone, rgdesc, rsaddr, rscfg, rstall, inds, outst;
  logic [6:0] aval;
  assign setaddr_s = rsaddr;
  assign addrval_s = aval;
  g6lc_usbd_ep0 ep0(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0),
    .setup_data_i(sd), .setup_valid_i(svld), .setup_start_i(sstart), .setup_done_o(sdone),
    .req_get_desc_o(rgdesc), .req_set_addr_o(rsaddr), .req_set_cfg_o(rscfg),
    .addr_val_o(aval), .req_stall_o(rstall), .in_data_stage_o(inds), .out_status_o(outst));

  // xfer
  logic [7:0] od = 0; logic ovld = 0, osop = 0, oeop = 0;
  logic oacc, oack, onak;
  logic [15:0] baddr; logic [7:0] bwdata; logic bwe;
  logic istart = 0; logic [15:0] ilen = 0;
  logic [15:0] iraddr; logic irreq;
  logic [7:0] idata; logic ivld, ieop, ibusy; logic iready = 1;
  g6lc_usbd_xfer xf(
    .clk_i(clk), .rst_ni(rst_n), .test_en_i(1'b0), .ep_i(4'd1),
    .out_data_i(od), .out_valid_i(ovld), .out_sop_i(osop), .out_eop_i(oeop),
    .out_accept_o(oacc), .out_ack_o(oack), .out_nak_o(onak),
    .buf_addr_o(baddr), .buf_wdata_o(bwdata), .buf_we_o(bwe),
    .in_start_i(istart), .in_len_i(ilen), .in_rdata_i(8'hA0 + iraddr[7:0]),
    .in_raddr_o(iraddr), .in_rreq_o(irreq),
    .in_data_o(idata), .in_valid_o(ivld), .in_eop_o(ieop), .in_ready_i(iready),
    .in_busy_o(ibusy));

  // capture buffer writes
  logic [7:0] bufmem [0:255];
  always @(posedge clk) if (bwe) bufmem[baddr[7:0]] <= bwdata;

  logic ack_seen = 0;
  always @(posedge clk) if (oack) ack_seen <= 1'b1;

  logic rsaddr_seen = 0, rgdesc_seen = 0, rscfg_seen = 0, rstall_seen = 0;
  always @(posedge clk) begin
    if (rsaddr) rsaddr_seen <= 1'b1;
    if (rgdesc) rgdesc_seen <= 1'b1;
    if (rscfg) rscfg_seen <= 1'b1;
    if (rstall) rstall_seen <= 1'b1;
  end

  task automatic send_setup(input logic [7:0] bm, input logic [7:0] br, input logic [15:0] wv, input logic [15:0] wl);
    logic [7:0] bytes [0:7];
    begin
      bytes[0]=bm; bytes[1]=br; bytes[2]=wv[7:0]; bytes[3]=wv[15:8];
      bytes[4]=8'd0; bytes[5]=8'd0; bytes[6]=wl[7:0]; bytes[7]=wl[15:8];
      for (int i = 0; i < 8; i++) begin
        @(negedge clk);
        sd = bytes[i]; svld = 1; sstart = (i == 0);
      end
      @(negedge clk);
      svld = 0; sstart = 0;
      repeat (3) @(negedge clk);
    end
  endtask

  initial begin
    repeat (4) @(negedge clk); rst_n = 1; repeat (2) @(negedge clk);

    // regs: write DCTL run+connect, read back
    @(negedge clk); raddr = 8'h00; rwd = 32'h3; rwe = 1; rvld = 1;
    @(negedge clk); rvld = 0; rwe = 0;
    repeat (1) @(negedge clk);
    if (!runstop || !conn) begin $display("FAIL usbd: dctl"); errors++; end

    // ep0: SetAddress(5) device-request: bm=0x00, br=5, wValue=addr 0x15
    send_setup(8'h00, 8'd5, 16'h0015, 16'd0);
    if (!rsaddr_seen) begin $display("FAIL usbd: setaddress not decoded"); errors++; end
    repeat (2) @(negedge clk);
    if (devaddr !== 7'h15) begin $display("FAIL usbd: addr capture %h", devaddr); errors++; end

    // GetDescriptor: bm=0x80, br=6, wLength=18
    send_setup(8'h80, 8'd6, 16'h0100, 16'd18);
    if (!rgdesc_seen) begin $display("FAIL usbd: getdesc not decoded"); errors++; end
    if (!inds) begin $display("FAIL usbd: in data stage not detected"); errors++; end

    // SetConfiguration
    send_setup(8'h00, 8'd9, 16'h0001, 16'd0);
    if (!rscfg_seen) begin $display("FAIL usbd: setcfg not decoded"); errors++; end
    cfgd = 1;

    // unsupported -> stall
    send_setup(8'h00, 8'd99, 16'd0, 16'd0);
    if (!rstall_seen) begin $display("FAIL usbd: stall not decoded"); errors++; end

    // xfer OUT: 4 bytes
    for (int i = 0; i < 4; i++) begin
      @(negedge clk);
      od = 8'h30 + i; ovld = 1; osop = (i == 0); oeop = (i == 3);
    end
    @(negedge clk); ovld = 0; osop = 0; oeop = 0;
    repeat (3) @(negedge clk);
    if (!ack_seen) begin $display("FAIL usbd: out ack"); errors++; end
    if (bufmem[0] !== 8'h30 || bufmem[3] !== 8'h33) begin
      $display("FAIL usbd: buf content %h %h", bufmem[0], bufmem[3]); errors++;
    end

    // xfer IN: 4 bytes
    ilen = 16'd4;
    @(negedge clk); istart = 1;
    @(negedge clk); istart = 0;
    repeat (30) @(negedge clk);
    if (ibusy) begin $display("FAIL usbd: in still busy"); errors++; end

    if (errors == 0) $display("PASS tb_g6lc_usbd");
    else $fatal(1, "FAIL tb_g6lc_usbd errors=%0d", errors);
    $finish;
  end
endmodule
