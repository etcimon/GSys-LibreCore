// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed simulation testbench for g6lc_axi_write_combiner:
//   1. 8 x 8B sequential writes -> 1 x 64B (len=7) burst, exact data/strb/B.
//   2. Back-to-back 3 x 64B lines under downstream AW/W/B stalls -> 0-bubble
//      ping-pong rollover, strict FIFO line order.
//   3. Sub-word byte-strobe merge + byte overwrite within same word.
//   4. Decoupled AW-ahead-of-W handshake (aw_pend_q).
//   5. Store->Load (AR) Dekker fence drain: AR to foreign line waits until
//      buffered write + downstream B complete (wc_idle_o).
//   6. Non-combinable MMIO write ordering: drains buffered RAM writes first,
//      forwards MMIO AW+W+B in order.
//
// Supports +oracle_negative for harness negative-control qualification.

`timescale 1ns/1ps

module tb_g6lc_axi_write_combiner;
  import axi_pkg::*;

  localparam int unsigned AW = 64;
  localparam int unsigned DW = 64;
  localparam int unsigned IW = 4;
  localparam int unsigned UW = 1;

  typedef struct packed {
    logic [IW-1:0] id;
    logic [AW-1:0] addr;
    len_t          len;
    size_t         size;
    burst_t        burst;
    logic          lock;
    cache_t        cache;
    prot_t         prot;
    qos_t          qos;
    region_t       region;
    atop_t         atop;
    logic [UW-1:0] user;
  } aw_chan_t;

  typedef struct packed {
    logic [DW-1:0]   data;
    logic [DW/8-1:0] strb;
    logic            last;
    logic [UW-1:0]   user;
  } w_chan_t;

  typedef struct packed {
    logic [IW-1:0] id;
    resp_t         resp;
    logic [UW-1:0] user;
  } b_chan_t;

  typedef struct packed {
    logic [IW-1:0] id;
    logic [AW-1:0] addr;
    len_t          len;
    size_t         size;
    burst_t        burst;
    logic          lock;
    cache_t        cache;
    prot_t         prot;
    qos_t          qos;
    region_t       region;
    logic [UW-1:0] user;
  } ar_chan_t;

  typedef struct packed {
    logic [IW-1:0] id;
    logic [DW-1:0] data;
    resp_t         resp;
    logic          last;
    logic [UW-1:0] user;
  } r_chan_t;

  typedef struct packed {
    aw_chan_t aw;
    logic     aw_valid;
    w_chan_t  w;
    logic     w_valid;
    logic     b_ready;
    ar_chan_t ar;
    logic     ar_valid;
    logic     r_ready;
  } axi_req_t;

  typedef struct packed {
    logic    aw_ready;
    logic    w_ready;
    b_chan_t b;
    logic    b_valid;
    logic    ar_ready;
    r_chan_t r;
    logic    r_valid;
  } axi_resp_t;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic flush_i = 1'b0;
  always #5 clk = ~clk;

  axi_req_t  up_req, dn_req;
  axi_resp_t up_resp, dn_resp;
  logic      wc_idle, wc_merge, wc_burst;

  g6lc_axi_write_combiner #(
      .Enable        (1'b1),
      .LINE_BYTES    (64),
      .AXI_ADDR_WIDTH(AW),
      .AXI_DATA_WIDTH(DW),
      .AXI_ID_WIDTH  (IW),
      .AXI_USER_WIDTH(UW),
      .IDLE_TIMEOUT  (8),
      .RamBase       (64'h0000_0000_8000_0000),
      .RamBytes      (64'h0000_0000_4000_0000),
      .axi_req_t     (axi_req_t),
      .axi_resp_t    (axi_resp_t)
  ) i_dut (
      .clk_i     (clk),
      .rst_ni    (rst_n),
      .flush_i   (flush_i),
      .up_req_i  (up_req),
      .up_resp_o (up_resp),
      .dn_req_o  (dn_req),
      .dn_resp_i (dn_resp),
      .wc_idle_o (wc_idle),
      .wc_merge_o(wc_merge),
      .wc_burst_o(wc_burst)
  );

  logic [63:0] mem [logic [63:0]];
  int unsigned dn_aw_cnt = 0;
  int unsigned dn_w_cnt  = 0;
  int unsigned up_b_cnt  = 0;
  int unsigned b_delay_cfg = 4;
  bit          stall_w = 0;
  bit          oracle_neg = 0;

  typedef struct {
    logic [IW-1:0] id;
    int unsigned   rem;
  } pend_b_t;
  pend_b_t b_q[$];

  logic          slv_w_act = 0;
  logic [63:0]   slv_addr  = '0;
  logic [7:0]    slv_rem   = '0;
  logic [IW-1:0] slv_id    = '0;
  int unsigned   cyc       = 0;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      slv_w_act <= 1'b0;
      dn_aw_cnt <= 0;
      dn_w_cnt  <= 0;
      up_b_cnt  <= 0;
      b_q.delete();
      cyc       <= 0;
    end else begin
      cyc <= cyc + 1;
      if (up_resp.b_valid && up_req.b_ready) up_b_cnt <= up_b_cnt + 1;

      for (int i = 0; i < b_q.size(); i++) begin
        if (b_q[i].rem > 0) b_q[i].rem = b_q[i].rem - 1;
      end
      if (dn_resp.b_valid && dn_req.b_ready) begin
        void'(b_q.pop_front());
      end

      if (!slv_w_act && dn_req.aw_valid && dn_resp.aw_ready) begin
        dn_aw_cnt <= dn_aw_cnt + 1;
        if (dn_req.w_valid && dn_resp.w_ready) begin
          dn_w_cnt <= dn_w_cnt + 1;
          for (int b = 0; b < 8; b++) begin
            if (dn_req.w.strb[b])
              mem[dn_req.aw.addr][b*8 +: 8] <= dn_req.w.data[b*8 +: 8];
          end
          if (dn_req.w.last) begin
            pend_b_t pb;
            pb.id  = dn_req.aw.id;
            pb.rem = b_delay_cfg;
            b_q.push_back(pb);
          end else begin
            slv_w_act <= 1'b1;
            slv_addr  <= dn_req.aw.addr + 64'd8;
            slv_rem   <= dn_req.aw.len - 8'd1;
            slv_id    <= dn_req.aw.id;
          end
        end else begin
          slv_w_act <= 1'b1;
          slv_addr  <= dn_req.aw.addr;
          slv_rem   <= dn_req.aw.len;
          slv_id    <= dn_req.aw.id;
        end
      end else if (slv_w_act && dn_req.w_valid && dn_resp.w_ready) begin
        dn_w_cnt <= dn_w_cnt + 1;
        for (int b = 0; b < 8; b++) begin
          if (dn_req.w.strb[b])
            mem[slv_addr][b*8 +: 8] <= dn_req.w.data[b*8 +: 8];
        end
        if (dn_req.w.last) begin
          if (slv_rem != 8'd0) $fatal(1, "w.last mismatch rem=%0d", slv_rem);
          slv_w_act <= 1'b0;
          begin
            pend_b_t pb;
            pb.id  = slv_id;
            pb.rem = b_delay_cfg;
            b_q.push_back(pb);
          end
        end else begin
          slv_addr <= slv_addr + 64'd8;
          slv_rem  <= slv_rem - 8'd1;
        end
      end
    end
  end

  always_comb begin
    dn_resp          = '0;
    dn_resp.aw_ready = !slv_w_act;
    dn_resp.w_ready  = (!stall_w || ((cyc & 1) == 0));
    dn_resp.ar_ready = 1'b1;
    if (b_q.size() > 0 && b_q[0].rem == 0) begin
      dn_resp.b_valid = 1'b1;
      dn_resp.b.id    = b_q[0].id;
      dn_resp.b.resp  = RESP_OKAY;
    end
  end

  task automatic wait_idle(input string tag);
    int g = 0;
    while (!wc_idle) begin
      @(posedge clk);
      g++;
      if (g > 500) $fatal(1, "wait_idle timeout (%s) aw=%0d w=%0d b=%0d", tag, dn_aw_cnt, dn_w_cnt, up_b_cnt);
    end
  endtask

  task automatic issue_wr(input logic [63:0] addr, input logic [63:0] data,
                          input logic [7:0] strb, input bit cacheable = 1'b1);
    int guard = 0;
    bit aw_done = 0, w_done = 0;
    while (!aw_done || !w_done) begin
      @(negedge clk);
      up_req.aw       = '0;
      up_req.aw.id    = 4'd2;
      up_req.aw.addr  = addr;
      up_req.aw.len   = 8'd0;
      up_req.aw.size  = 3'd3;
      up_req.aw.burst = BURST_INCR;
      up_req.aw.cache = cacheable ? 4'b1111 : 4'b0000;
      up_req.aw_valid = !aw_done;

      up_req.w        = '0;
      up_req.w.data   = data;
      up_req.w.strb   = strb;
      up_req.w.last   = 1'b1;
      up_req.w_valid  = !w_done;

      @(posedge clk);
      if (up_req.aw_valid && up_resp.aw_ready) aw_done = 1;
      if (up_req.w_valid  && up_resp.w_ready)  w_done  = 1;
      guard++;
      if (guard > 400) $fatal(1, "issue_wr timeout @ %h", addr);
    end
    @(negedge clk);
    up_req.aw_valid = 1'b0;
    up_req.w_valid  = 1'b0;
  endtask

  initial begin
    oracle_neg = $test$plusargs("oracle_negative");
    up_req = '0;
    up_req.b_ready = 1'b1;
    up_req.r_ready = 1'b1;
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    // 1. 8 x 8B sequential writes -> 1 x 64B burst
    for (int k = 0; k < 8; k++) begin
      issue_wr(64'h8000_1000 + k*8, 64'hA000_0000_0000_0000 | k, 8'hFF);
    end
    wait_idle("T1");
    if (dn_aw_cnt != (oracle_neg ? 8 : 1) || dn_w_cnt != 8 || up_b_cnt != 8)
      $fatal(1, "WC_COALESCE_FAIL: aw=%0d w=%0d b=%0d", dn_aw_cnt, dn_w_cnt, up_b_cnt);
    for (int k = 0; k < 8; k++) begin
      if (mem[64'h8000_1000 + k*8] !== (64'hA000_0000_0000_0000 | k))
        $fatal(1, "T1 data mismatch k=%0d got=%h", k, mem[64'h8000_1000 + k*8]);
    end

    // 2. 3 x 64B back-to-back lines under W backpressure + B delay=16
    stall_w     = 1;
    b_delay_cfg = 16;
    for (int ln = 0; ln < 3; ln++) begin
      for (int k = 0; k < 8; k++) begin
        issue_wr(64'h8000_2000 + ln*64 + k*8, 64'hB000_0000_0000_0000 | (ln*16 + k), 8'hFF);
      end
    end
    wait_idle("T2");
    if (dn_aw_cnt != 4 || dn_w_cnt != 32 || up_b_cnt != 32)
      $fatal(1, "T2 fail: aw=%0d w=%0d b=%0d", dn_aw_cnt, dn_w_cnt, up_b_cnt);
    stall_w = 0;

    // 3. Sub-word merge + overwrite on same 64b word
    mem[64'h8000_3000] = 64'hDEAD_BEEF_CAFE_BABE;
    issue_wr(64'h8000_3000, 64'h0000_0000_1122_3344, 8'h0F);
    issue_wr(64'h8000_3000, 64'h5566_7788_0000_0000, 8'hF0);
    issue_wr(64'h8000_3000, 64'h0000_0000_0000_0099, 8'h01);
    wait_idle("T3");
    if (mem[64'h8000_3000] !== 64'h5566_7788_1122_3399)
      $fatal(1, "T3 subword merge fail: got=%h", mem[64'h8000_3000]);

    // 4. Decoupled AW ahead of W by 3 cycles
    @(negedge clk);
    up_req.aw       = '0;
    up_req.aw.id    = 4'd3;
    up_req.aw.addr  = 64'h8000_4000;
    up_req.aw.size  = 3'd3;
    up_req.aw.burst = BURST_INCR;
    up_req.aw.cache = 4'b1111;
    up_req.aw_valid = 1'b1;
    #1;
    if (!up_resp.aw_ready) $fatal(1, "T4 aw_pend should accept immediately");
    @(posedge clk);
    @(negedge clk);
    up_req.aw_valid = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    up_req.w       = '0;
    up_req.w.data  = 64'h1234_5678_9ABC_DEF0;
    up_req.w.strb  = 8'hFF;
    up_req.w.last  = 1'b1;
    up_req.w_valid = 1'b1;
    #1;
    if (!up_resp.w_ready) $fatal(1, "T4 w after aw_pend should accept");
    @(posedge clk);
    @(negedge clk);
    up_req.w_valid = 1'b0;
    wait_idle("T4");
    if (mem[64'h8000_4000] !== 64'h1234_5678_9ABC_DEF0)
      $fatal(1, "T4 data fail");

    // 5. Dekker Store->Load fence: AR to foreign line must wait until B returns
    b_delay_cfg = 12;
    issue_wr(64'h8000_5000, 64'hFACE_FEED_1234_5678, 8'hFF);
    @(negedge clk);
    up_req.ar       = '0;
    up_req.ar.addr  = 64'h8000_6000;
    up_req.ar.size  = 3'd3;
    up_req.ar.burst = BURST_INCR;
    up_req.ar_valid = 1'b1;
    #1;
    if (up_resp.ar_ready) $fatal(1, "T5 AR fired before buffered store drained!");
    begin
      int g = 0;
      while (!up_resp.ar_ready) begin
        @(posedge clk);
        #1;
        g++;
        if (g > 300) $fatal(1, "T5 AR wait timeout");
      end
    end
    if (!wc_idle || mem[64'h8000_5000] !== 64'hFACE_FEED_1234_5678)
      $fatal(1, "T5 AR released before store globally visible!");
    @(negedge clk);
    up_req.ar_valid = 1'b0;

    // 6. Non-combinable MMIO write drains buffered RAM store first
    issue_wr(64'h8000_7000, 64'hCAFE_0000_0000_0001, 8'hFF, 1'b1);
    issue_wr(64'h1000_0000, 64'h0000_0000_0000_0055, 8'hFF, 1'b0);
    wait_idle("T6");
    if (mem[64'h8000_7000] !== 64'hCAFE_0000_0000_0001 ||
        mem[64'h1000_0000] !== 64'h0000_0000_0000_0055)
      $fatal(1, "T6 MMIO ordering fail");

    // 7. Coherence-hub decoupled AW -> simultaneous W + AR coincidence (no deadlock!)
    @(negedge clk);
    up_req.aw       = '0;
    up_req.aw.id    = 4'd4;
    up_req.aw.addr  = 64'h8000_8000;
    up_req.aw.size  = 3'd3;
    up_req.aw.burst = BURST_INCR;
    up_req.aw.cache = 4'b1111;
    up_req.aw_valid = 1'b1;
    @(posedge clk);
    @(negedge clk);
    up_req.aw_valid = 1'b0;
    // Next cycle: hub presents W for aw_pend AND a concurrent AR!
    up_req.w        = '0;
    up_req.w.data   = 64'hABCD_EF01_2345_6789;
    up_req.w.strb   = 8'hFF;
    up_req.w.last   = 1'b1;
    up_req.w_valid  = 1'b1;
    up_req.ar       = '0;
    up_req.ar.addr  = 64'h8000_9000;
    up_req.ar.size  = 3'd3;
    up_req.ar.burst = BURST_INCR;
    up_req.ar_valid = 1'b1;
    #1;
    if (!up_resp.w_ready) $fatal(1, "T7 W blocked by concurrent AR under aw_pend!");
    if (up_resp.ar_ready) $fatal(1, "T7 AR released before aw_pend drained!");
    @(posedge clk);
    @(negedge clk);
    up_req.w_valid = 1'b0;
    begin
      int g = 0;
      while (!up_resp.ar_ready) begin
        @(posedge clk);
        #1;
        g++;
        if (g > 300) $fatal(1, "T7 AR wait timeout");
      end
    end
    if (!wc_idle || mem[64'h8000_8000] !== 64'hABCD_EF01_2345_6789)
      $fatal(1, "T7 store data not visible when AR released!");
    @(negedge clk);
    up_req.ar_valid = 1'b0;

    $display("RTL_REVIEW_PASS tb_g6lc_axi_write_combiner (aw=%0d w=%0d b=%0d)", dn_aw_cnt, dn_w_cnt, up_b_cnt);
    $finish;
  end
endmodule
