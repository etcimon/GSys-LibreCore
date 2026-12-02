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

  // Fixed-latency in-order read memory. AR is always ready. Burst beats are
  // scheduled in request order, allowing multiple bursts to be outstanding
  // exactly as they are on the same-ID AXI read channel.
  logic [63:0] ev_data [0:127];
  int unsigned ev_avail [0:127];
  int ev_head=0, ev_tail=0;
  int unsigned next_avail=0;
  int unsigned cycle_count=0;
  logic overflow_error=0;
  logic [63:0] exp_addr [0:127];
  int exp_head=0, exp_tail=0;
  int write_rsp_count=0;
  int write_aw_count=0, write_beat_count=0;
  int cur_aw_beats=0, cur_w_beats=0, inval_count=0;
  logic [7:0] aw_len_hist [0:7];
  logic aw_seen=0, wlast_seen=0, b_pending=0, iv_q=0;
  logic [1:0] inv_delay=0;
  logic r_valid_q=0, b_valid_q=0;
  logic [63:0] r_data_q=0;
  logic [7:0] ar_len_q [0:7];

  task automatic model_push_burst(input logic [63:0] base, input logic [7:0] len);
    int start_cycle;
    int idx;
    begin
      start_cycle = cycle_count + 4;
      if (next_avail > start_cycle) start_cycle = next_avail;
      for (int i = 0; i <= len; i++) begin
        idx = (ev_tail + 1) % 128;
        if (idx == ev_head) overflow_error = 1'b1;
        ev_data[ev_tail] = base + 64'(i) * 64'd8 + 64'h1000;
        ev_avail[ev_tail] = start_cycle + i;
        ev_tail = idx;
      end
      next_avail = start_cycle + 32'(len) + 1;
    end
  endtask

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

  always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ev_head = 0;
      ev_tail = 0;
      next_avail = 0;
      cycle_count <= 0;
      r_valid_q <= 1'b0;
      r_data_q <= 64'h0;
      aw_seen <= 1'b0; wlast_seen <= 1'b0; b_pending <= 1'b0;
      cur_aw_beats <= 0; cur_w_beats <= 0;
      b_valid_q <= 1'b0;
      inv_delay <= 0; ir <= 0; id <= 0;
    end else begin
      cycle_count <= cycle_count + 1;
      r_valid_q <= 1'b0;
      if ((ev_head != ev_tail) && (ev_avail[ev_head] <= cycle_count)) begin
        r_valid_q <= 1'b1;
        r_data_q <= ev_data[ev_head];
        ev_head = (ev_head + 1) % 128;
      end
      if (areq.ar_valid && aresp.ar_ready) model_push_burst(areq.ar.addr, areq.ar.len);

      if (areq.aw_valid && aresp.aw_ready) begin
        aw_seen <= 1'b1;
        cur_aw_beats <= 32'(areq.aw.len) + 1;
        cur_w_beats <= (areq.w_valid && aresp.w_ready) ? 1 : 0;
      end else if (areq.w_valid && aresp.w_ready) begin
        cur_w_beats <= cur_w_beats + 1;
      end
      if (areq.w_valid && aresp.w_ready && areq.w.last) wlast_seen <= 1'b1;
      if ((aw_seen || (areq.aw_valid && aresp.aw_ready)) &&
          (wlast_seen || (areq.w_valid && aresp.w_ready && areq.w.last)) &&
          !b_pending) b_pending <= 1'b1;
      b_valid_q <= b_pending;
      if (b_pending) begin
        aw_seen <= 1'b0;
        wlast_seen <= 1'b0;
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
      if (areq.ar_valid && aresp.ar_ready) begin
        if (ar_count < 8) ar_len_q[ar_count] <= areq.ar.len;
        ar_count++;
      end
      if (req && gnt && !we) begin
        read_accepts++;
        exp_addr[exp_tail] = addr;
        exp_tail++;
      end
      if (req && gnt && we) begin
        write_accepts++;
        if (rsp_count < 17) write_before_read_done <= 1;
      end
      if (areq.aw_valid && aresp.aw_ready) begin
        if (write_aw_count < 8) aw_len_hist[write_aw_count] <= areq.aw.len;
        write_aw_count++;
      end
      if (areq.w_valid && aresp.w_ready) write_beat_count++;
      iv_q <= iv;
      if (iv && ir) begin
        inval_seen <= 1;
        if ((inval_count == 0 && ia !== 64'h3000) ||
            (inval_count == 1 && ia !== 64'h3040) ||
            (inval_count == 2 && ia !== 64'h3050) ||
            (inval_count == 3 && ia !== 64'h3070) ||
            (inval_count == 4 && ia !== 64'h3080) ||
            (inval_count == 5 && ia !== 64'h3090) ||
            inval_count > 5) begin
          $display("FAIL invalidation %0d address %x", inval_count, ia); errors++;
        end
        inval_count++;
      end
      if (aresp.b_valid && areq.b_ready) begin
        if (cur_w_beats != cur_aw_beats) begin
          $display("FAIL write burst beat count w=%0d aw=%0d", cur_w_beats, cur_aw_beats); errors++;
        end
      end
      if (rvalid && (exp_head != exp_tail)) begin
        if (rdata !== (exp_addr[exp_head] + 64'h1000)) begin
          $display("FAIL read response %0d data %x expected %x", rsp_count, rdata,
                   exp_addr[exp_head] + 64'h1000); errors++;
        end
        exp_head++;
        rsp_count++;
      end else if (rvalid) begin
        write_rsp_count++;
      end
    end
  end

  task automatic send_read(input logic [63:0] a);
    begin
      @(negedge clk);
      req = 1'b1;
      we = 1'b0;
      addr = a;
    end
  endtask

  task automatic drop_req;
    begin @(negedge clk); req=0; we=0; end
  endtask

  initial begin
    repeat(3) @(negedge clk); rst_n=1;

    // Four contiguous reads enter on consecutive cycles and coalesce into one
    // four-beat burst after the short accumulation window.
    send_read(64'h2000);
    send_read(64'h2008);
    send_read(64'h2010);
    send_read(64'h2018);
    @(negedge clk); req=0;
    if (read_accepts != 4) begin
      $display("FAIL expected four consecutive read accepts got %0d", read_accepts); errors++;
    end

    wait (rsp_count == 4);
    @(negedge clk);
    if ((ar_count != 1) || (ar_len_q[0] != 8'd3)) begin
      $display("FAIL first contiguous run ar_count=%0d len=%0d", ar_count, ar_len_q[0]); errors++;
    end

    // Eight contiguous reads must become two back-to-back four-beat bursts.
    // This exercises accumulation-window restart while earlier burst data is
    // still outstanding.
    for (int i = 0; i < 8; i++) send_read(64'h2100 + 64'(i) * 64'd8);
    @(negedge clk); req=0;
    if (read_accepts != 12) begin
      $display("FAIL expected twelve read accepts got %0d", read_accepts); errors++;
    end
    wait (rsp_count == 12);
    @(negedge clk);
    if ((ar_count != 3) || (ar_len_q[1] != 8'd3) || (ar_len_q[2] != 8'd3)) begin
      $display("FAIL burst pipelining ar_count=%0d lens=%0d,%0d,%0d",
               ar_count, ar_len_q[0], ar_len_q[1], ar_len_q[2]); errors++;
    end

    // A contiguous run crossing the AXI 4 KiB boundary must split at the
    // boundary: two two-beat bursts rather than one illegal four-beat burst.
    for (int i = 0; i < 4; i++) send_read(64'h2ff0 + 64'(i) * 64'd8);
    @(negedge clk); req=0;
    wait (rsp_count == 16);
    @(negedge clk);
    if ((ar_count != 5) || (ar_len_q[3] != 8'd1) || (ar_len_q[4] != 8'd1)) begin
      $display("FAIL 4KiB split ar_count=%0d lens=%0d,%0d", ar_count, ar_len_q[3], ar_len_q[4]); errors++;
    end

    // A write presented behind an outstanding read is an ordering barrier.
    send_read(64'h2200);
    @(negedge clk); req=0;
    @(negedge clk); req=1; we=1; addr=64'h3000; wdata=64'hdeadbeef; be=8'hff;
    @(negedge clk);
    if (write_accepts != 0) begin
      $display("FAIL write accepted before read response drain"); errors++;
    end
    wait (rsp_count == 17);
    wait (write_accepts == 1);
    @(negedge clk); req=0;
    wait (write_rsp_count == 1);

    repeat(4) @(negedge clk);
    if (!inval_seen) begin
      $display("FAIL write completed without invalidation request");
      errors++;
    end

    // Four contiguous aligned writes are accepted back to back, coalesced
    // into one four-beat AXI write burst, and produce four ordered leaf-level
    // write-completion responses after the burst invalidations.
    for (int i = 0; i < 4; i++) begin
      @(negedge clk); req=1; we=1; addr=64'h3040 + 64'(i) * 64'd8;
      wdata=64'h1000 + 64'(i); be=8'hff;
    end
    @(negedge clk); req=0; we=0;
    wait (write_rsp_count == 5);
    repeat(2) @(negedge clk);
    if ((write_accepts != 5) || (write_aw_count != 2) ||
        (aw_len_hist[0] != 8'd0) || (aw_len_hist[1] != 8'd3)) begin
      $display("FAIL contiguous write burst accepts=%0d aw=%0d lens=%0d,%0d",
               write_accepts, write_aw_count, aw_len_hist[0], aw_len_hist[1]); errors++;
    end

    // A four-write contiguous run crossing a 64-byte cache line splits so one
    // invalidation sideband iterates over every 16-byte L1 line in each burst: one beat then three.
    for (int i = 0; i < 4; i++) begin
      @(negedge clk); req=1; we=1; addr=64'h3078 + 64'(i) * 64'd8;
      wdata=64'h2000 + 64'(i); be=8'hff;
    end
    @(negedge clk); req=0; we=0;
    wait (write_rsp_count == 9);
    repeat(2) @(negedge clk);
    if ((write_accepts != 9) || (write_aw_count != 4) ||
        (aw_len_hist[2] != 8'd0) || (aw_len_hist[3] != 8'd2) ||
        (write_beat_count != 9)) begin
      $display("FAIL cacheline write split accepts=%0d aw=%0d lens=%0d,%0d beats=%0d",
               write_accepts, write_aw_count, aw_len_hist[2], aw_len_hist[3], write_beat_count); errors++;
    end

    if (write_before_read_done) begin
      $display("FAIL write accepted before final read response");
      errors++;
    end
    if (overflow_error) begin
      $display("FAIL mock read-response event queue overflowed");
      errors++;
    end
    if (errors == 0) $display("PASS tb_g6lc_net_dma_axi");
    else $fatal(1, "FAIL tb_g6lc_net_dma_axi");
    $finish;
  end
endmodule
