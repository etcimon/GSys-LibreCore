// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Directed test for the dedicated pipelined network DMA AXI adapter.

module tb_g6lc_net_dma_axi;
  typedef struct packed {
    logic [3:0] id;
    logic [63:0] addr;
    logic [7:0] len;
    logic [2:0] size;
    logic [1:0] burst;
    logic [3:0] cache;
  } axi_addr_t;
  typedef struct packed {
    logic [63:0] data;
    logic [7:0] strb;
    logic last;
  } axi_w_t;
  typedef struct packed {
    logic [3:0] id;
    logic [1:0] resp;
  } axi_b_t;
  typedef struct packed {
    logic [3:0] id;
    logic [63:0] data;
    logic [1:0] resp;
    logic last;
  } axi_r_t;
  typedef struct packed {
    axi_addr_t aw;
    axi_w_t w;
    axi_addr_t ar;
    logic aw_valid;
    logic w_valid;
    logic b_ready;
    logic ar_valid;
    logic r_ready;
  } axi_req_t;
  typedef struct packed {
    logic aw_ready;
    logic w_ready;
    axi_b_t b;
    logic b_valid;
    logic ar_ready;
    axi_r_t r;
    logic r_valid;
  } axi_resp_t;

  logic clk=0, rst_n=0;
  logic req=0, gnt, we=0, rvalid, err;
  logic [63:0] addr=0, wdata=0, rdata;
  logic [7:0] be=0;
  axi_req_t areq;
  axi_resp_t aresp;
  logic iv, ir, id;
  logic [63:0] ia;
  int errors=0;
  int read_accepts=0, write_accepts=0, ar_count=0, rsp_count=0;
  logic write_before_read_done=0;
  logic inval_seen=0;
  int ar_at_first_rsp=0;

  always #5 clk=~clk;

  g6lc_net_dma_axi #(
    .IdWidth(4), .DmaId(4'h0), .InvalEn(1'b1), .ReadDepth(8),
    .axi_req_t(axi_req_t), .axi_resp_t(axi_resp_t)
  ) dut(
    .clk_i(clk), .rst_ni(rst_n), .inflight_o(),
    .dma_req_i(req), .dma_gnt_o(gnt), .dma_we_i(we), .dma_addr_i(addr),
    .dma_wdata_i(wdata), .dma_be_i(be), .dma_rvalid_o(rvalid),
    .dma_rdata_o(rdata), .dma_err_o(err),
    .mst_req_o(areq), .mst_resp_i(aresp),
    .inval_valid_o(iv), .inval_addr_o(ia), .inval_ready_i(ir), .inval_done_i(id)
  );

  // Fixed-latency in-order read memory. AR is always ready; data returns four
  // cycles later as address plus a constant so ordering is directly checkable.
  logic [2:0] rdv=0;
  logic [63:0] rda [0:2];
  logic aw_seen=0, w_seen=0, b_pending=0;
  logic [1:0] inv_delay=0;
  logic r_valid_q=0, b_valid_q=0;
  logic [63:0] r_data_q=0;

  always_comb begin
    aresp = '0;
    aresp.aw_ready = 1'b1;
    aresp.w_ready = 1'b1;
    aresp.ar_ready = 1'b1;
    aresp.b.id = 4'h0;
    aresp.b.resp = 2'b00;
    aresp.r.id = 4'h0;
    aresp.r.resp = 2'b00;
    aresp.r.last = 1'b1;
    aresp.r_valid = r_valid_q;
    aresp.r.data = r_data_q;
    aresp.b_valid = b_valid_q;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rdv <= '0;
      rda[0] <= 0; rda[1] <= 0; rda[2] <= 0;
      r_valid_q <= 1'b0;
      r_data_q <= 64'h0;
      aw_seen <= 1'b0; w_seen <= 1'b0; b_pending <= 1'b0;
      b_valid_q <= 1'b0;
      inv_delay <= 0; ir <= 0; id <= 0;
    end else begin
      r_valid_q <= rdv[2];
      r_data_q <= rda[2] + 64'h1000;
      rdv <= {rdv[1:0], areq.ar_valid};
      rda[2] <= rda[1]; rda[1] <= rda[0]; rda[0] <= areq.ar.addr;

      if (areq.aw_valid) aw_seen <= 1'b1;
      if (areq.w_valid) w_seen <= 1'b1;
      if (aw_seen && w_seen && !b_pending) b_pending <= 1'b1;
      b_valid_q <= b_pending;
      if (b_pending) begin
        aw_seen <= 1'b0;
        w_seen <= 1'b0;
        b_pending <= 1'b0;
      end

      if (iv) begin
        inv_delay <= {inv_delay[0], 1'b1};
        ir <= inv_delay[0];
        id <= inv_delay[0];
      end else begin
        inv_delay <= 0; ir <= 0; id <= 0;
      end
    end
  end

  always @(posedge clk) begin
    if (rst_n) begin
      if (areq.ar_valid && aresp.ar_ready) ar_count++;
      if (req && gnt && !we) read_accepts++;
      if (req && gnt && we) begin
        write_accepts++;
        if (rsp_count < 5) write_before_read_done <= 1;
      end
      if (iv) begin
        inval_seen <= 1;
        if (ia !== 64'h3000) begin
          $display("FAIL invalidation address %x", ia); errors++;
        end
      end
      if (rvalid) begin
        if (rsp_count == 0) ar_at_first_rsp = ar_count;
        if (rsp_count < 4 && rdata !== (64'h2000 + 64'(rsp_count) * 64'h10 + 64'h1000)) begin
          $display("FAIL read response %0d data %x", rsp_count, rdata); errors++;
        end
        rsp_count++;
      end
    end
  end

  task automatic drop_req;
    begin @(negedge clk); req=0; we=0; end
  endtask

  initial begin
    repeat(3) @(negedge clk); rst_n=1;

    // Four reads enter on consecutive cycles and issue four pipelined ARs.
    @(negedge clk); req=1; we=0; addr=64'h2000;
    @(negedge clk); addr=64'h2010;
    @(negedge clk); addr=64'h2020;
    @(negedge clk); addr=64'h2030;
    @(negedge clk); req=0;
    if (read_accepts != 4) begin
      $display("FAIL expected four consecutive read accepts got %0d", read_accepts); errors++;
    end

    wait (rsp_count == 4);
    @(negedge clk);
    if (ar_at_first_rsp < 4) begin
      $display("FAIL reads were not pipelined to AXI ar_at_first_rsp=%0d", ar_at_first_rsp); errors++;
    end

    // A write presented behind an outstanding read is an ordering barrier.
    @(negedge clk); req=1; we=0; addr=64'h2040;
    @(negedge clk); req=0;
    @(negedge clk); req=1; we=1; addr=64'h3000; wdata=64'hdeadbeef; be=8'hff;
    @(negedge clk);
    if (write_accepts != 0) begin
      $display("FAIL write accepted before read response drain"); errors++;
    end
    wait (rsp_count == 5);
    wait (write_accepts == 1);
    @(negedge clk); req=0;
    wait (rsp_count == 6);

    repeat(4) @(negedge clk);
    if (!inval_seen) begin
      $display("FAIL write completed without invalidation request");
      errors++;
    end
    if (write_before_read_done) begin
      $display("FAIL write accepted before final read response");
      errors++;
    end
    if (errors == 0) $display("PASS tb_g6lc_net_dma_axi");
    else $fatal(1, "FAIL tb_g6lc_net_dma_axi");
    $finish;
  end
endmodule
