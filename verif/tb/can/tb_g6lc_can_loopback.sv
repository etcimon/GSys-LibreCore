// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Loopback smoke bench, PeliCAN register ABI: a single controller in
// self-test mode (MOD.STM) transmits standard and extended frames; its
// own receiver must parse them back bit-exact through the PeliCAN frame
// window. Validates: pelican core -> tx serializer -> bit timing -> rx
// parser -> acceptance filter -> rx fifo -> pelican readback.

module tb_g6lc_can_loopback;
  logic clk = 0;
  logic rst_n = 0;
  logic req = 0, we = 0;
  logic [7:0] addr = 0;
  logic [7:0] wdata = 0, rdata;
  logic canrx = 1'b1, cantx, irq;
  int errors = 0;

  always #5 clk = ~clk;

  g6lc_can dut(
    .clk_i(clk), .rst_ni(rst_n),
    .reg_req_i(req), .reg_we_i(we), .reg_addr_i(addr),
    .reg_wdata_i(wdata), .reg_rdata_o(rdata),
    .can_rx_i(canrx), .can_tx_o(cantx), .irq_o(irq)
  );

  task automatic wreg(input logic [7:0] a, input logic [7:0] d);
    begin
      @(negedge clk);
      req = 1; we = 1; addr = a; wdata = d;
      @(negedge clk);
      req = 0; we = 0;
    end
  endtask

  task automatic rreg(input logic [7:0] a, output logic [7:0] d);
    begin
      @(negedge clk);
      req = 1; we = 0; addr = a;
      #1 d = rdata;
      @(negedge clk);
      req = 0;
    end
  endtask

  // pelican init: bit timing brp=1 (tq=2clk), tseg1=4tq, tseg2=2tq,
  // then enter self-test operating mode
  task automatic peli_init();
    begin
      wreg(8'd6, 8'h01);        // BTR0 brp=1
      wreg(8'd7, {1'b0, 3'd1, 4'd3}); // BTR1 tseg2-1=1 tseg1-1=3
      // acceptance filter: all don't-care (pelican amr 1 = don't-care),
      // exactly what a stock driver writes for accept-all operation
      wreg(8'd20, 8'hff);
      wreg(8'd21, 8'hff);
      wreg(8'd22, 8'hff);
      wreg(8'd23, 8'hff);
      wreg(8'd0, 8'h4);         // MOD: STM self-test, clear reset
    end
  endtask

  task automatic send(input logic [28:0] id, input logic ide, input logic [3:0] dlc,
                      input logic [63:0] data);
    logic [7:0] sr;
    int tmo;
    logic [7:0] tmp;
    begin
      wreg(8'd16, {ide, 1'b0, 2'b0, dlc});
      if (!ide) begin
        wreg(8'd17, id[10:3]);
        wreg(8'd18, {id[2:0], 5'b0});
        for (int i = 0; i < dlc && i < 8; i++)
          wreg(8'd19 + i, data[8*(8-i)-1 -: 8]);
      end else begin
        wreg(8'd17, id[28:21]);
        wreg(8'd18, id[20:13]);
        wreg(8'd19, id[12:5]);
        wreg(8'd20, {id[4:0], 3'b0});
        for (int i = 0; i < dlc && i < 8; i++)
          wreg(8'd21 + i, data[8*(8-i)-1 -: 8]);
      end
      wreg(8'd1, 8'h1);  // CMR.TR
      // poll SR: bit5 tx-active rises then falls
      tmo = 0; sr = 0;
      while (!sr[5] && tmo < 3000) begin rreg(8'd2, sr); tmo++; end
      if (tmo >= 3000) begin
        $display("FAIL tx never active"); errors++;
      end
      tmo = 0;
      while (sr[5] && tmo < 3000) begin rreg(8'd2, sr); tmo++; end
      if (tmo >= 3000) begin
        $display("FAIL tx never completes"); errors++;
      end
    end
  endtask

  task automatic expect_rx(input logic [28:0] id, input logic ide, input logic [3:0] dlc,
                           input logic [63:0] data);
    logic [7:0] fi, b, ir;
    logic [28:0] gotid;
    logic [63:0] gotdat;
    int tmo;
    begin
      tmo = 0; ir = 0;
      while (!ir[0] && tmo < 2000) begin rreg(8'd3, ir); tmo++; end
      if (!ir[0]) begin
        $display("FAIL no rx interrupt"); errors++;
      end else begin
        gotid = 0; gotdat = 0;
        rreg(8'd16, fi);
        if (fi[7] !== ide) begin
          $display("FAIL rx ide %b exp %b", fi[7], ide); errors++;
        end
        if (fi[3:0] !== dlc) begin
          $display("FAIL rx dlc %x exp %x", fi[3:0], dlc); errors++;
        end
        if (!ide) begin
          rreg(8'd17, b); gotid[10:3] = b;
          rreg(8'd18, b); gotid[2:0] = b[7:5];
          for (int i = 0; i < dlc && i < 8; i++) begin
            rreg(8'd19 + i, b);
            gotdat[8*(8-i)-1 -: 8] = b;
          end
        end else begin
          rreg(8'd17, b); gotid[28:21] = b;
          rreg(8'd18, b); gotid[20:13] = b;
          rreg(8'd19, b); gotid[12:5] = b;
          rreg(8'd20, b); gotid[4:0] = b[7:3];
          for (int i = 0; i < dlc && i < 8; i++) begin
            rreg(8'd21 + i, b);
            gotdat[8*(8-i)-1 -: 8] = b;
          end
        end
        if (gotid !== id) begin
          $display("FAIL rx id %x exp %x", gotid, id); errors++;
        end
        if (dlc != 0 && (gotdat >> ((8-dlc)*8)) !== (data >> ((8-dlc)*8))) begin
          $display("FAIL rx data %x exp %x", gotdat, data); errors++;
        end
        wreg(8'd1, 8'h4);  // CMR.RRB release
      end
    end
  endtask

  initial begin
    repeat (8) @(negedge clk);
    rst_n = 1;
    repeat (4) @(negedge clk);
    peli_init();
    repeat (20) @(negedge clk);

    send(29'h155, 1'b0, 4'd8, 64'hDEADBEEF12345678);
    repeat (30) @(negedge clk);
    expect_rx(29'h155, 1'b0, 4'd8, 64'hDEADBEEF12345678);

    send(29'h7ff, 1'b0, 4'd1, 64'hff00000000000000);
    repeat (30) @(negedge clk);
    expect_rx(29'h7ff, 1'b0, 4'd1, 64'hff00000000000000);

    send(29'h18E0C421 & 29'h1FFFFFFF, 1'b1, 4'd4, 64'hcafe000000000000);
    repeat (30) @(negedge clk);
    expect_rx(29'h18E0C421 & 29'h1FFFFFFF, 1'b1, 4'd4, 64'hcafe000000000000);

    if (errors == 0) $display("PASS tb_g6lc_can_loopback");
    else $display("FAIL tb_g6lc_can_loopback errors=%0d", errors);
    $finish;
  end

  initial begin
    #3000000;
    $display("FAIL tb_g6lc_can_loopback timeout");
    $finish;
  end

endmodule
