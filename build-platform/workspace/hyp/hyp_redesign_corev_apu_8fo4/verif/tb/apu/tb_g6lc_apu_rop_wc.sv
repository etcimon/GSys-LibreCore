// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_g6lc_apu_rop_wc — directed bench for the NR4-WC / FP10-A output-merge
// pixel write-combiner & NR1 burst coalescer (g6lc_apu_rop_wc,
// specs/architecture/performance-area-scalability.md §16.2/§16.4, on the
// §14.1 apu_mp burst port).  A byte-addressable apmem slave model consumes
// the NR1 write bursts exactly per §14.1 (beat0 at request accept, beats
// 1..N-1 streamed on the per-beat req_ready strobe, one rsp after the B
// beat); a golden byte memory applies the same upstream pixel writes in
// program order, so every case proves the coalescing preserved per-pixel
// order and dropped nothing.
//
// Cases:
//   1  same-beat RGBA8 pair + 4xR8 lanes -> 6 px -> 2 beats / 1 burst
//   2  16xRGBA8 over a 64B line -> 8 beats / 1 burst (16x reduction)
//   3  overdraw: later pixel wins -> mem word 0xCAFE55BE
//   4  64B-line cross + address jump + dom switch -> 4 bursts, all bytes
//   5  mp_rsp.err -> sticky err_o
//   6  Enable=0 tie-off (all outputs 0)
//   7  CS-2d ping-pong: accept-while-drain + bounded stall on 2-bank
//      occupancy (directed)

`timescale 1ns/1ps

module tb_g6lc_apu_rop_wc;
  import g6lc_apu_mp_pkg::*;

  // ------------------------------------------------------------------
  // clock / reset
  // ------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n;
  always #5 clk = ~clk;

  // ------------------------------------------------------------------
  // DUT (Enable=1) ports
  // ------------------------------------------------------------------
  logic        pix_valid_i, pix_ready_o, pix_dom_i, flush_i, idle_o;
  logic        mp_busy_o;
  logic [63:0] pix_addr_i, pix_wdata_i;
  logic [7:0]  pix_wstrb_i;
  logic        mp_req_valid_o, mp_req_ready_i;
  apu_mp_req_t mp_req_o;
  logic        mp_rsp_valid_i;
  apu_mp_rsp_t slv_rsp;
  logic        err_o;
  logic [31:0] perf_pix_in_o, perf_beats_out_o, perf_bursts_out_o;
  logic        park_en = 1'b0;

  g6lc_apu_rop_wc #(
    .Enable(1'b1), .MaxBurst(8)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .pix_valid_i(pix_valid_i), .pix_ready_o(pix_ready_o),
    .pix_addr_i(pix_addr_i), .pix_wdata_i(pix_wdata_i),
    .pix_wstrb_i(pix_wstrb_i), .pix_dom_i(pix_dom_i),
    .flush_i(flush_i), .park_en_i(park_en), .idle_o(idle_o), .mp_busy_o(mp_busy_o),
    .mp_req_valid_o(mp_req_valid_o), .mp_req_ready_i(mp_req_ready_i),
    .mp_req_o(mp_req_o),
    .mp_rsp_valid_i(mp_rsp_valid_i), .mp_rsp_i(slv_rsp),
    .err_o(err_o),
    .perf_pix_in_o(perf_pix_in_o), .perf_beats_out_o(perf_beats_out_o),
    .perf_bursts_out_o(perf_bursts_out_o)
  );

  // Enable=0 tie-off instance: inputs driven hard, every output must stay 0.
  logic        off_pixv, off_ready, off_dom, off_flush, off_idle;
  logic [63:0] off_addr, off_wdata;
  logic [7:0]  off_strb;
  logic        off_mpv, off_mpr, off_rspv, off_err;
  apu_mp_req_t off_req;
  apu_mp_rsp_t off_rsp;
  logic [31:0] off_pixin, off_beats, off_bursts;

  g6lc_apu_rop_wc #(
    .Enable(1'b0), .MaxBurst(8)
  ) dut_off (
    .clk_i(clk), .rst_ni(rst_n),
    .pix_valid_i(off_pixv), .pix_ready_o(off_ready),
    .pix_addr_i(off_addr), .pix_wdata_i(off_wdata),
    .pix_wstrb_i(off_strb), .pix_dom_i(off_dom),
    .flush_i(off_flush), .park_en_i(park_en), .idle_o(off_idle),
    .mp_req_valid_o(off_mpv), .mp_req_ready_i(mp_req_ready_i),
    .mp_req_o(off_req),
    .mp_rsp_valid_i(mp_rsp_valid_i), .mp_rsp_i(slv_rsp),
    .err_o(off_err),
    .perf_pix_in_o(off_pixin), .perf_beats_out_o(off_beats),
    .perf_bursts_out_o(off_bursts)
  );

  // ------------------------------------------------------------------
  // byte-addressable memories (all test addrs < 64 KiB -> [15:0] index)
  //   mem      : written by the apmem slave from DUT NR1 bursts
  //   gold_mem : written by send_pix from the upstream pixel stream
  // ------------------------------------------------------------------
  localparam int MEM_BYTES = 65536;
  logic [7:0] mem      [0:MEM_BYTES-1];
  logic [7:0] gold_mem [0:MEM_BYTES-1];

  function automatic int midx(input logic [63:0] a);
    return int'(a[15:0]);
  endfunction

  // ------------------------------------------------------------------
  // apmem slave model (§14.1 write burst):
  //   M_IDLE   accept a new request (beat0 on wdata/wstrb), req_ready=1
  //   M_AW     one-cycle committed gap (req_ready=0)
  //   M_STREAM accept beats 1..N-1 on the per-beat req_ready strobe
  //   M_DONE   one rsp_valid pulse (err if injected), then M_IDLE
  // addr is captured once as the burst base; apmem/AXI auto-increments.
  // ------------------------------------------------------------------
  localparam int M_IDLE=0, M_AW=1, M_STREAM=2, M_DONE=3;
  int        mstate;
  logic [63:0] m_base;
  logic [3:0]  m_nb, m_sent;
  logic        m_err_q;
  logic        rspv_q, rspe_q, rspl_q;
  int unsigned req_cnt;
  logic [3:0]  beats_log [0:255];
  logic [63:0] addr_log  [0:255];
  logic        dom_log   [0:255];
  logic        err_inject;
  logic [2:0]  b_delay;

  assign mp_req_ready_i = (mstate==M_IDLE) || (mstate==M_STREAM);
  assign mp_rsp_valid_i = rspv_q;
  always_comb begin
    slv_rsp.last  = rspl_q;
    slv_rsp.rdata = 64'd0;
    slv_rsp.err   = rspe_q;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      mstate  <= M_IDLE;
      m_base  <= '0;
      m_nb    <= 4'd0;
      m_sent  <= 4'd0;
      m_err_q <= 1'b0;
      rspv_q  <= 1'b0; rspe_q <= 1'b0; rspl_q <= 1'b0;
      req_cnt <= 0;
      b_delay  <= '0;
    end else begin
      rspv_q <= 1'b0;
      unique case (mstate)
        M_IDLE: if (mp_req_valid_o) begin
          // request accept: beat0 is on wdata/wstrb, addr is the base
          m_base <= mp_req_o.addr;
          m_nb   <= (mp_req_o.beats < 4'd2) ? 4'd1 : mp_req_o.beats;
          m_sent <= 4'd1;
          m_err_q<= err_inject;
          for (int b = 0; b < 8; b++)
            if (mp_req_o.wstrb[b])
              mem[midx(mp_req_o.addr)+b] <= mp_req_o.wdata[b*8 +: 8];
          beats_log[req_cnt] <= mp_req_o.beats;
          addr_log [req_cnt] <= mp_req_o.addr;
          dom_log  [req_cnt] <= mp_req_o.dom;
          req_cnt  <= req_cnt + 1;
          mstate   <= ((mp_req_o.beats < 4'd2) ? 4'd1 : mp_req_o.beats) <= 4'd1
                      ? M_DONE : M_AW;
        end
        M_AW: mstate <= M_STREAM;
        M_STREAM: if (mp_req_valid_o) begin
          // beat index m_sent lands at m_base + m_sent*8
          for (int b = 0; b < 8; b++)
            if (mp_req_o.wstrb[b])
              mem[midx(m_base + (64'(m_sent) << 3))+b] <= mp_req_o.wdata[b*8 +: 8];
          if (m_sent == (m_nb - 4'd1)) mstate <= M_DONE;
          else                        m_sent <= m_sent + 4'd1;
        end
        M_DONE: begin
          if (b_delay != 3'd2 && m_base == 64'h8000) b_delay <= b_delay + 3'd1;
          else begin
            b_delay <= '0;
            rspv_q <= 1'b1; rspe_q <= m_err_q; rspl_q <= 1'b1;
            mstate <= M_IDLE;
          end
        end
        default: mstate <= M_IDLE;
      endcase
    end
  end

  // ------------------------------------------------------------------
  // self-check plumbing
  // ------------------------------------------------------------------
  int unsigned checks;
  int unsigned errors;

  task automatic chk_val(input string tag, input logic [63:0] got,
                         input logic [63:0] exp);
    checks++;
    if (got !== exp) begin
      $display("  MISMATCH %s: got=%0d/%h exp=%0d/%h", tag, got, got, exp, exp);
      errors++;
    end
  endtask

  task automatic chk_true(input string tag, input logic cond);
    checks++;
    if (!cond) begin
      $display("  FAIL %s", tag);
      errors++;
    end
  endtask

  // compare the DUT-written memory against the golden pixel-order memory
  // over the byte index range [base, base+n)
  task automatic chk_mem(input string tag, input int base, input int n);
    int mism;
    int first;
    begin
      mism = 0; first = -1;
      for (int i = 0; i < n; i++) begin
        if (mem[base+i] !== gold_mem[base+i]) begin
          if (first < 0) first = i;
          mism++;
        end
      end
      checks++;
      if (mism != 0) begin
        $display("  MISMATCH %s: %0d byte mismatches in [%0d,%0d) first@+%0d got=%02h exp=%02h",
                 tag, mism, base, base+n, first,
                 mem[base+first], gold_mem[base+first]);
        errors += mism;
      end
    end
  endtask

  // upstream pixel driver: hold pix_valid until the DUT registers a real
  // accept (perf_pix_in_o increments).  We deliberately do NOT sample the
  // combinational pix_ready_o here — it is computed from pix_addr_i and is
  // stale for a delta after we change the address, which would let the
  // loop exit on a phantom ready and drop the pixel.  perf_pix_in_o is a
  // registered accept indicator, race-free across stalls/drains.
  task automatic send_pix(input logic [63:0] a, input logic [63:0] d,
                          input logic [7:0] s, input logic dm);
    int unsigned p0;
    begin
      @(negedge clk);
      p0 = perf_pix_in_o;
      pix_valid_i = 1'b1; pix_addr_i = a; pix_wdata_i = d;
      pix_wstrb_i = s;   pix_dom_i   = dm;
      while (perf_pix_in_o == p0) @(negedge clk);  // wait for real accept
      pix_valid_i = 1'b0;                           // deassert post-accept
      // golden reference: apply this pixel's enabled bytes in order
      for (int b = 0; b < 8; b++)
        if (s[b]) gold_mem[midx(a)+b] = d[b*8 +: 8];
    end
  endtask

  // explicit batch/barrier flush: hold flush_i until both banks drain.
  // CS-2d: flush_i is level-sensitive like the real wc_flush_w — a
  // collect run buffered while the drain bank is busy can only hand off
  // once the drain slot frees, so a single-cycle pulse could be missed
  // and strand the collect bank (idle_o would never assert).
  task automatic do_flush;
    begin
      @(negedge clk); flush_i = 1'b1;
      while (!idle_o) @(negedge clk);
      flush_i = 1'b0;
    end
  endtask

  // wait until the buffer is empty and no NR1 burst is in flight
  task automatic wait_idle;
    begin
      while (!idle_o) @(negedge clk);
    end
  endtask

  // ------------------------------------------------------------------
  // main
  // ------------------------------------------------------------------
  initial begin
    // DUT inputs idle
    rst_n=0; pix_valid_i=0; pix_addr_i=0; pix_wdata_i=0;
    pix_wstrb_i=0; pix_dom_i=0; flush_i=0;
    err_inject=0;
    // Enable=0 instance sees constant "active" inputs (must sink them all)
    off_pixv=1; off_addr=64'hDEAD_BEEF_1234_5678; off_wdata=64'hA5A5_5A5A_C3C3_3C3C;
    off_strb=8'hFF; off_dom=1; off_flush=1;
    off_mpr=1; off_rspv=1;
    for (int i=0;i<MEM_BYTES;i++) begin mem[i]=8'd0; gold_mem[i]=8'd0; end
    checks=0; errors=0;

    repeat (6) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ================================================================
    // CASE 1 — same-beat RGBA8 pair + 4xR8 lanes -> 6 px -> 2 beats,
    //          1 NR1 burst (beats=2).  Bytes at 0x1000..0x100F.
    // ================================================================
    begin : case1
      int unsigned p0,b0,br0,r0;
      @(negedge clk);
      p0=perf_pix_in_o; b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      // beat0 @0x1000: two RGBA8 pixels (strb 0x0F then 0xF0, disjoint)
      send_pix(64'h1000, 64'h1122_3344_5566_7788, 8'h0F, 1'b1);
      send_pix(64'h1000, 64'hAABB_CCDD_EEFF_0011, 8'hF0, 1'b1);
      // beat1 @0x1008: four R8 pixels, one byte lane each
      send_pix(64'h1008, 64'h0000_0000_0000_0001, 8'h01, 1'b1);
      send_pix(64'h1008, 64'h0000_0000_0000_0002, 8'h02, 1'b1);
      send_pix(64'h1008, 64'h0000_0000_0000_0004, 8'h04, 1'b1);
      send_pix(64'h1008, 64'h0000_0000_0000_0008, 8'h08, 1'b1);
      do_flush; wait_idle;
      chk_val("c1 pix_in+6",  {32'd0,perf_pix_in_o-p0},   64'd6);
      chk_val("c1 beats_out+2",{32'd0,perf_beats_out_o-b0},64'd2);
      chk_val("c1 bursts_out+1",{32'd0,perf_bursts_out_o-br0},64'd1);
      chk_val("c1 req_cnt+1", {32'd0,req_cnt-r0},        64'd1);
      chk_val("c1 burst beats==2", {32'd0,beats_log[r0]},64'd2);
      chk_val("c1 burst addr==0x1000",{32'd0,addr_log[r0]},64'h1000);
      chk_mem("c1 mem", midx(64'h1000), 16);
      $display("CASE 1 RGBA8+R8 same-beat/append coalescing: ok");
    end

    // ================================================================
    // CASE 2 — 16xRGBA8 across a 64B line -> 8 beats / 1 burst
    //          (beats=8).  Bytes at 0x2000..0x203F.
    // ================================================================
    begin : case2
      int unsigned p0,b0,br0,r0;
      @(negedge clk);
      p0=perf_pix_in_o; b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      // 16 pixels: pairs share each 8B beat (strb 0x0F lo / 0xF0 hi).
      // even i -> low 4 bytes, odd i -> high 4 bytes of the beat.
      for (int i = 0; i < 16; i++) begin
        send_pix(64'h2000 + (64'(i/2) << 3),
                 (i % 2 == 0) ? {32'h0, 32'hC0DE_0000 + i}
                              : {32'hC0DE_0000 + i, 32'h0},
                 (i % 2 == 0) ? 8'h0F : 8'hF0, 1'b1);
      end
      do_flush; wait_idle;
      chk_val("c2 pix_in+16", {32'd0,perf_pix_in_o-p0},  64'd16);
      chk_val("c2 beats_out+8",{32'd0,perf_beats_out_o-b0},64'd8);
      chk_val("c2 bursts_out+1",{32'd0,perf_bursts_out_o-br0},64'd1);
      chk_val("c2 req_cnt+1", {32'd0,req_cnt-r0},        64'd1);
      chk_val("c2 burst beats==8", {32'd0,beats_log[r0]},64'd8);
      chk_mem("c2 mem", midx(64'h2000), 64);
      $display("CASE 2 16xRGBA8 -> 8 beats/1 burst (16x): ok");
    end

    // ================================================================
    // CASE 3 — overdraw ordering: later pixel wins.
    //   A=0xDEADBEEF strb0x0F, B=0xCAFEBABE strb0x0F (overwrite bytes0-3),
    //   C byte1=0x55 strb0x02 -> word@0x3000 == 0xCAFE55BE.
    // ================================================================
    begin : case3
      int unsigned p0,b0,br0,r0;
      logic [31:0] word;
      @(negedge clk);
      p0=perf_pix_in_o; b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      send_pix(64'h3000, 64'h0000_0000_DEAD_BEEF, 8'h0F, 1'b1);
      send_pix(64'h3000, 64'h0000_0000_CAFE_BABE, 8'h0F, 1'b1);
      send_pix(64'h3000, 64'h0000_0000_0000_5500, 8'h02, 1'b1); // byte1=0x55
      do_flush; wait_idle;
      chk_val("c3 pix_in+3",  {32'd0,perf_pix_in_o-p0},   64'd3);
      chk_val("c3 beats_out+1",{32'd0,perf_beats_out_o-b0},64'd1);
      chk_val("c3 bursts_out+1",{32'd0,perf_bursts_out_o-br0},64'd1);
      chk_val("c3 req_cnt+1", {32'd0,req_cnt-r0},        64'd1);
      word = {mem[midx(64'h3003)],mem[midx(64'h3002)],
              mem[midx(64'h3001)],mem[midx(64'h3000)]};
      chk_val("c3 overdraw word==0xCAFE55BE", {32'd0,word}, 64'hCAFE_55BE);
      chk_mem("c3 mem", midx(64'h3000), 8);
      $display("CASE 3 overdraw later-wins 0xCAFE55BE: ok");
    end

    // ================================================================
    // CASE 4 — discontinuity / 64B-line cross / dom switch.
    //   0x3038 then 0x3040 (crosses 64B -> burst1 of 1 beat)
    //   0x3040,0x3048 (burst2 of 2 beats) then jump 0x5000 (->burst3,1b)
    //   0x5000 dom1 then 0x5008,0x5010 dom0 (dom switch ->burst4,2b)
    //   -> 4 NR1 bursts, every byte matches.
    // ================================================================
    begin : case4
      int unsigned p0,b0,br0,r0;
      @(negedge clk);
      p0=perf_pix_in_o; b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      send_pix(64'h3038, 64'h1111_1111_1111_1111, 8'hFF, 1'b1);
      send_pix(64'h3040, 64'h2222_2222_2222_2222, 8'hFF, 1'b1); // 64B cross -> drain b1
      send_pix(64'h3048, 64'h3333_3333_3333_3333, 8'hFF, 1'b1); // append b2
      send_pix(64'h5000, 64'h4444_4444_4444_4444, 8'hFF, 1'b1); // jump -> drain b2
      send_pix(64'h5008, 64'h5555_5555_5555_5555, 8'hFF, 1'b0); // dom switch -> drain b3
      send_pix(64'h5010, 64'h6666_6666_6666_6666, 8'hFF, 1'b0); // append b4 dom0
      do_flush; wait_idle;
      chk_val("c4 pix_in+6",  {32'd0,perf_pix_in_o-p0},   64'd6);
      chk_val("c4 beats_out+6",{32'd0,perf_beats_out_o-b0},64'd6);
      chk_val("c4 bursts_out+4",{32'd0,perf_bursts_out_o-br0},64'd4);
      chk_val("c4 req_cnt+4", {32'd0,req_cnt-r0},        64'd4);
      chk_val("c4 b1 beats==1", {32'd0,beats_log[r0+0]}, 64'd1);
      chk_val("c4 b2 beats==2", {32'd0,beats_log[r0+1]}, 64'd2);
      chk_val("c4 b3 beats==1", {32'd0,beats_log[r0+2]}, 64'd1);
      chk_val("c4 b4 beats==2", {32'd0,beats_log[r0+3]}, 64'd2);
      chk_val("c4 b4 dom==0",   {32'd0,dom_log[r0+3]},   64'd0);
      chk_mem("c4 mem lo", midx(64'h3038), 24);   // 0x3038..0x304F
      chk_mem("c4 mem hi", midx(64'h5000), 24);   // 0x5000..0x5017
      $display("CASE 4 discontinuity/64B/dom -> 4 bursts: ok");
    end

    // ================================================================
    // CASE 5 — downstream error: mp_rsp.err -> sticky err_o.
    // ================================================================
    begin : case5
      int unsigned b0,br0,r0;
      @(negedge clk);
      b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      send_pix(64'h6000, 64'h1234_5678_9ABC_DEF0, 8'hFF, 1'b1);
      send_pix(64'h6008, 64'h0FED_CBA9_8765_4321, 8'hFF, 1'b1);
      err_inject = 1'b1;
      do_flush; wait_idle;
      err_inject = 1'b0;
      chk_val("c5 beats_out+2",{32'd0,perf_beats_out_o-b0},64'd2);
      chk_val("c5 bursts_out+1",{32'd0,perf_bursts_out_o-br0},64'd1);
      chk_val("c5 req_cnt+1", {32'd0,req_cnt-r0},        64'd1);
      chk_true("c5 err_o sticky==1", err_o === 1'b1);
      @(posedge clk); @(negedge clk);
      chk_true("c5 err_o held==1",   err_o === 1'b1);
      chk_mem("c5 mem", midx(64'h6000), 16);
      $display("CASE 5 mp_rsp.err -> sticky err_o: ok");
    end

    // ================================================================
    // CASE 7 — CS-2d ping-pong accept-while-drain.
    //   Fill the collect bank to MaxBurst, force a miss-handoff, then
    //   prove pix_ready_o stays 1 and the pixel is accepted while the
    //   drain bank is still streaming the previous burst; then prove a
    //   genuine miss stalls until the drain payload storage frees at the
    //   first B-wait cycle (bounded 2-bank occupancy) — with no NR1-ready
    //   bypass into pix_ready — is accepted then, and its successor
    //   parks through the B response.
    //   Bursts: {0x8000 x8b}, {0x9000,0x9008 x2b}, {0xA000 x1b}.
    // ================================================================
    begin : case7
      int unsigned p0,b0,br0,r0;
      @(negedge clk);
      park_en=1'b1;
      p0=perf_pix_in_o; b0=perf_beats_out_o; br0=perf_bursts_out_o; r0=req_cnt;
      // 8 consecutive beats -> collect bank full (MaxBurst=8), no drain
      for (int i = 0; i < 8; i++)
        send_pix(64'h8000 + (64'(i) << 3),
                 64'hDDDD_DDDD_DDDD_DDDD, 8'hFF, 1'b1);
      // jump -> collect miss: c(8 beats) hands off to d, c seeds @0x9000
      send_pix(64'h9000, 64'h1111_1111_1111_1111, 8'hFF, 1'b1);
      // d is now draining the 8-beat burst (~10+ cycles of D_ISSUE).
      // Present an append-beat @0x9008: must be accepted WHILE d drains.
      @(negedge clk); #1;   // settle comb before sampling ready/valid
      pix_valid_i=1'b1; pix_addr_i=64'h9008;
      pix_wdata_i=64'h2222_2222_2222_2222; pix_wstrb_i=8'hFF; pix_dom_i=1'b1;
      #1;
      chk_true("c7 pix_ready while drain active", pix_ready_o===1'b1);
      chk_true("c7 mp_req streaming",          mp_req_valid_o===1'b1);
      chk_true("c7 drain bank busy",           mp_busy_o===1'b1);
      @(posedge clk); @(negedge clk);
      chk_val("c7 append accepted during drain",
              {32'd0,perf_pix_in_o-(p0+64'd9)}, 64'd1);
      pix_valid_i=1'b0;
      // golden reference for the manually-driven pixel
      for (int b = 0; b < 8; b++)
        gold_mem[midx(64'h9008)+b] = 8'h22;
      // genuine miss @0xA000 while BOTH banks occupied -> bounded stall
      @(negedge clk); #1;
      pix_valid_i=1'b1; pix_addr_i=64'hA000;
      pix_wdata_i=64'h3333_3333_3333_3333; pix_wstrb_i=8'hFF; pix_dom_i=1'b1;
      #1;
      chk_true("c7 miss stalls while both banks busy",
               pix_ready_o===1'b0);
      // A registered transfer boundary isolates NR1 ready from pix_ready.
      while (!(mp_req_valid_o && mp_req_ready_i && m_sent == 4'd7)) @(negedge clk);
      chk_true("c7 no ready bypass", !pix_ready_o && mp_busy_o);
      @(negedge clk);
      chk_true("c7 recycle before B", pix_ready_o && !mp_rsp_valid_i && mp_busy_o && !idle_o && !mp_req_valid_o);
      @(negedge clk);
      pix_valid_i=1'b0;
      chk_true("c7 miss accepted once", perf_pix_in_o==(p0+64'd11));
      while (!mp_rsp_valid_i) @(negedge clk);
      chk_true("c7 port held through B", mp_busy_o && !idle_o && !mp_req_valid_o);
      @(negedge clk);
      chk_true("c7 next burst immediately follows B",
               mp_req_valid_o && mp_req_o.addr == 64'h9000 && mp_req_o.beats == 4'd2);
      for (int b = 0; b < 8; b++)
        gold_mem[midx(64'hA000)+b] = 8'h33;
      do_flush; wait_idle;
      chk_val("c7 pix_in+11",  {32'd0,perf_pix_in_o-p0},    64'd11);
      chk_val("c7 beats_out+11",{32'd0,perf_beats_out_o-b0},64'd11);
      chk_val("c7 bursts_out+3",{32'd0,perf_bursts_out_o-br0},64'd3);
      chk_val("c7 req_cnt+3",   {32'd0,req_cnt-r0},         64'd3);
      chk_val("c7 b1 beats==8", {32'd0,beats_log[r0+0]},    64'd8);
      chk_val("c7 b2 beats==2", {32'd0,beats_log[r0+1]},    64'd2);
      chk_val("c7 b3 beats==1", {32'd0,beats_log[r0+2]},    64'd1);
      chk_mem("c7 mem 8-beat", midx(64'h8000), 64);
      chk_mem("c7 mem 2-beat", midx(64'h9000), 16);
      chk_mem("c7 mem 1-beat", midx(64'hA000), 8);
      $display("CASE 7 ping-pong accept-while-drain: ok");
    end

    // ================================================================
    // CASE 6 — Enable=0 tie-off: all outputs stay 0 despite active inputs.
    // ================================================================
    begin : case6
      repeat (8) @(negedge clk);
      chk_true("c6 pix_ready==0",  off_ready === 1'b0);
      chk_true("c6 idle==0",       off_idle  === 1'b0);
      chk_true("c6 mp_req_valid==0",off_mpv  === 1'b0);
      chk_true("c6 mp_req_o==0",   off_req   === '0);
      chk_true("c6 err==0",        off_err   === 1'b0);
      chk_true("c6 perf_pix==0",   off_pixin === 32'd0);
      chk_true("c6 perf_beats==0", off_beats === 32'd0);
      chk_true("c6 perf_bursts==0",off_bursts=== 32'd0);
      $display("CASE 6 Enable=0 tie-off: ok");
    end

    if (errors == 0)
      $display("PASS tb_g6lc_apu_rop_wc cases=7 checks=%0d errors=0", checks);
    else
      $display("FAIL tb_g6lc_apu_rop_wc cases=7 checks=%0d errors=%0d", checks, errors);
    $finish;
  end

endmodule : tb_g6lc_apu_rop_wc
