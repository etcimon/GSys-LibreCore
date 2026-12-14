// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Composition bench for g6lc_hdmi_display_top: AXI4 read master ->
// g6lc_hdmi_linebuf -> g6lc_hdmi_scanout -> g6lc_hdmi_tmds, with the
// virtio-gpu/simplefb scanout_t latch, VSync flip, RESOURCE_FLUSH event,
// and the 32bpp XRGB/BGRX -> RGB565 packing path. First simulation
// coverage for this module (previously lint-only debt).
//
// Geometry is shrunk (64x32) so a frame is 224*77 = 17,248 cycles.
// The AXI slave answers every AR with beats from a synthetic
// framebuffer indexed by addr[11:0], so the same pixel pattern is
// visible through SimpleFbBase, the virtio base, and the 32bpp base —
// base switches are verified on the AR address stream instead.
//
// Known limitation exercised, not asserted: in 32bpp mode the linebuf
// fetch pitch stays Stride=HAct*2 while each display line needs
// HAct*4 input bytes, so only display line 0 is pixel-exact; later
// lines read a half-pitch-shifted window (see AGENTS-todo).

`timescale 1ns/1ps

import g6lc_apu_vg_pkg::apu_vg_scanout_t;

module tb_g6lc_hdmi_display_top;
  localparam int unsigned HAct  = 64;
  localparam int unsigned VAct  = 32;
  localparam int unsigned HTotal = HAct + 16 + 96 + 48;  // 224
  localparam int unsigned VTotal = VAct + 10 + 2 + 33;   // 77
  localparam int unsigned NPIX   = HAct * VAct;          // 2048
  localparam logic [31:0] SIMPLE_FB = 32'h8ef0_0000;
  localparam logic [31:0] VG_BASE   = 32'h9000_0000;
  localparam logic [31:0] B32_BASE  = 32'hA000_0000;

  logic clk = 0, rst_ni = 0;
  always #5 clk = ~clk;

  // ---- scanout descriptor + flush ----
  apu_vg_scanout_t scanout_i;
  logic            scanout_flush_i;

  // ---- DUT ----
  wire        ar_valid_o, r_ready_o, hs_o, vs_o, de_o, display_event_o;
  wire [31:0] ar_addr_o;
  wire [7:0]  ar_len_o;
  wire [2:0]  ar_size_o;
  wire [1:0]  ar_burst_o;
  wire [9:0]  tmds_c0_o, tmds_c1_o, tmds_c2_o;

  g6lc_hdmi_display_top #(.HdmiEn(1'b1), .HAct(HAct), .VAct(VAct)) dut (
    .clk_i(clk), .rst_ni(rst_ni),
    .scanout_i(scanout_i), .scanout_flush_i(scanout_flush_i),
    .ar_valid_o(ar_valid_o), .ar_ready_i(1'b1),
    .ar_addr_o(ar_addr_o), .ar_len_o(ar_len_o),
    .ar_size_o(ar_size_o), .ar_burst_o(ar_burst_o),
    .r_valid_i(r_valid_i), .r_ready_o(r_ready_o),
    .r_data_i(r_data_i), .r_last_i(r_last_i),
    .hs_o(hs_o), .vs_o(vs_o), .de_o(de_o),
    .tmds_c0_o(tmds_c0_o), .tmds_c1_o(tmds_c1_o), .tmds_c2_o(tmds_c2_o),
    .display_event_o(display_event_o)
  );

  // HdmiEn=0 twin: every output must stay quiet.
  wire        off_ar_v, off_r_rdy, off_hs, off_vs, off_de, off_ev;
  wire [31:0] off_ar_addr;
  wire [7:0]  off_ar_len;
  wire [2:0]  off_ar_size;
  wire [1:0]  off_ar_burst;
  wire [9:0]  off_c0, off_c1, off_c2;
  g6lc_hdmi_display_top #(.HdmiEn(1'b0)) dut_off (
    .clk_i(clk), .rst_ni(rst_ni),
    .scanout_i(scanout_i), .scanout_flush_i(scanout_flush_i),
    .ar_valid_o(off_ar_v), .ar_ready_i(1'b1),
    .ar_addr_o(off_ar_addr), .ar_len_o(off_ar_len),
    .ar_size_o(off_ar_size), .ar_burst_o(off_ar_burst),
    .r_valid_i(1'b0), .r_ready_o(off_r_rdy),
    .r_data_i(64'h0), .r_last_i(1'b0),
    .hs_o(off_hs), .vs_o(off_vs), .de_o(off_de),
    .tmds_c0_o(off_c0), .tmds_c1_o(off_c1), .tmds_c2_o(off_c2),
    .display_event_o(off_ev)
  );

  // ---- synthetic framebuffer (indexed by addr[11:0]) ----
  // 16bpp line pitch 128B: y=off[11:7], beat=off[6:3], lane=x[1:0].
  function automatic logic [15:0] pix16(input int x, input int y);
    return {x[4:0], y[5:0], x[4:0] ^ y[4:0]};
  endfunction
  function automatic logic [63:0] beat16(input logic [31:0] a);
    int unsigned y, b;
    y = a[11:7];
    b = a[6:3];
    return {pix16(b * 4 + 3, y), pix16(b * 4 + 2, y),
            pix16(b * 4 + 1, y), pix16(b * 4 + 0, y)};
  endfunction
  // 32bpp B8G8R8X8 input: input line pitch 256B, 2 px32 per beat.
  // DUT packs px[23:16]->R, [15:8]->G, [7:0]->B into RGB565.
  function automatic logic [31:0] px32(input int x, input int y);
    return {8'h5A, x[7:0], x[7:0] ^ y[7:0], y[7:0]};
  endfunction
  function automatic logic [63:0] beat32(input logic [31:0] a);
    int unsigned iln, ki;
    iln = a[11:8];
    ki  = a[7:3];
    return {px32(2 * ki + 1, iln), px32(2 * ki, iln)};
  endfunction
  function automatic logic [15:0] exp32_565(input int x, input int y);
    // pack_rgb565(bgr=1): r=px[23:16], g=px[15:8], b=px[7:0]
    return {x[7:3], x[7:2] ^ y[7:2], y[7:3]};
  endfunction

  // ---- AXI read slave ----
  logic        r_valid_i = 0, r_last_i = 0;
  logic [63:0] r_data_i  = 0;
  logic [31:0] r_addr_q  = 0;
  logic [7:0]  r_len_q   = 0;
  logic        r_active_q = 0, r_32bpp_q = 0;
  logic [8:0]  r_beat_q  = 0;
  int          ar_count  = 0;
  localparam int AR_MAX = 1024;
  logic [31:0] ar_addr_seen [0:AR_MAX-1];
  logic [7:0]  ar_len_seen  [0:AR_MAX-1];
  logic [2:0]  ar_size_seen [0:AR_MAX-1];
  logic [1:0]  ar_burst_seen[0:AR_MAX-1];

  always_ff @(posedge clk) begin
    if (!rst_ni) begin
      r_active_q <= 1'b0; r_beat_q <= 9'd0;
      r_32bpp_q  <= 1'b0; ar_count <= 0;
    end else begin
      if (!r_active_q && ar_valid_o) begin
        r_addr_q    <= ar_addr_o;
        r_len_q     <= ar_len_o;
        r_32bpp_q   <= (ar_len_o == 8'd255);
        r_beat_q    <= 9'd0;
        r_active_q  <= 1'b1;
        if (ar_count < AR_MAX) begin
          ar_addr_seen [ar_count] <= ar_addr_o;
          ar_len_seen  [ar_count] <= ar_len_o;
          ar_size_seen [ar_count] <= ar_size_o;
          ar_burst_seen[ar_count] <= ar_burst_o;
        end
        ar_count <= ar_count + 1;
      end else if (r_active_q) begin
        if (r_valid_i && r_ready_o) begin
          if (r_beat_q == {1'b0, r_len_q}) r_active_q <= 1'b0;
          r_beat_q <= r_beat_q + 9'd1;
        end
      end
    end
  end

  always_comb begin
    if (r_active_q) begin
      r_valid_i = 1'b1;
      r_last_i  = (r_beat_q == {1'b0, r_len_q});
      r_data_i  = r_32bpp_q
                  ? beat32(r_addr_q + {20'h0, r_beat_q, 3'b0})
                  : beat16(r_addr_q + {20'h0, r_beat_q, 3'b0});
    end else begin
      r_valid_i = 1'b0;
      r_last_i  = 1'b0;
      r_data_i  = 64'h0;
    end
  end

  // ---- helpers ----
  int errors = 0, checks = 0;
  task automatic check(input string name, input logic ok);
    checks++;
    if (ok !== 1'b1) begin
      errors++;
      $display("FAIL %s", name);
    end
  endtask

  // Wait for a vs_o rising edge, then its fall (frame boundary behind us).
  // Negedge sampling avoids the posedge/NBA race on vs_o.
  task automatic wait_vs_rise;
    @(negedge clk);
    while (!vs_o) @(negedge clk);
    while (vs_o)  @(negedge clk);   // wait for fall -> frame boundary behind us
  endtask

  // Check one full frame of de_o/pix_q stream (16bpp pattern).
  // Sample at negedge: de_o/pix_q are stable mid-cycle, so there is no
  // posedge/NBA race. Each negedge advances exactly one scan cycle, so
  // consecutive active cycles yield one sample per pixel; the while only
  // skips blanking negedges. Bounded waits keep a broken DUT from hanging.
  task automatic check_frame16(input string tag);
    int i, bad, guard;
    logic [15:0] exp, got;
    bad = 0;
    for (i = 0; i < NPIX; i++) begin
      @(negedge clk);
      guard = 0;
      while (!de_o && guard < HTotal * VTotal * 2) begin @(negedge clk); guard++; end
      got = dut.gen_on.i_scanout.gen_on.pix_q;
      exp = pix16(i % HAct, i / HAct);
      if (got !== exp && bad < 4) begin
        bad++;
        $display("FAIL %s px%0d (x=%0d y=%0d) got=%04h exp=%04h",
                 tag, i, i % HAct, i / HAct, got, exp);
      end
      if (guard >= HTotal * VTotal * 2) begin
        errors++;
        $display("FAIL %s de_o stalled at px%0d", tag, i);
        return;
      end
    end
    checks++;
    if (bad != 0) begin errors++; $display("FAIL %s pixel mismatches=%0d", tag, bad); end
  endtask

  // Check display line0 of a 32bpp frame (the only pixel-exact line today).
  task automatic check_line0_32(input string tag);
    int i, bad, guard;
    logic [15:0] exp, got;
    bad = 0;
    for (i = 0; i < HAct; i++) begin
      @(negedge clk);
      guard = 0;
      while (!de_o && guard < HTotal * VTotal * 2) begin @(negedge clk); guard++; end
      got = dut.gen_on.i_scanout.gen_on.pix_q;
      exp = exp32_565(i, 0);
      if (got !== exp && bad < 4) begin
        bad++;
        $display("FAIL %s px%0d got=%04h exp=%04h", tag, i, got, exp);
      end
      if (guard >= HTotal * VTotal * 2) begin
        errors++;
        $display("FAIL %s de_o stalled at px%0d", tag, i);
        return;
      end
    end
    checks++;
    if (bad != 0) begin errors++; $display("FAIL %s line0 mismatches=%0d", tag, bad); end
  endtask

  initial begin
    int hs_cnt, vs_cnt, de_cnt, ev_seen, guard, tmds_trans;
    int ar_mark;

    // scanout disabled -> SimpleFbBase, 16bpp
    scanout_i = '{enabled: 1'b0, res_id: 32'h0, base_addr: 64'h0,
                  stride: 32'h0, width: 16'h0, height: 16'h0,
                  rect_x: 16'h0, rect_y: 16'h0, format: 8'h0,
                  flush_seq: 16'h0};
    scanout_flush_i = 1'b0;

    repeat (4) @(posedge clk);
    rst_ni = 1'b1;
    repeat (8) @(posedge clk);

    // HdmiEn=0 twin stays silent for the whole run (checked again at end).
    check("HdmiEn=0 ar_valid quiet",
          off_ar_v === 1'b0 && off_r_rdy === 1'b0);

    // --- Phase 1: simplefb 16bpp, one full frame ---
    wait_vs_rise;
    check_frame16("simplefb");

    // AR fetches must target SimpleFbBase + line*128
    guard = 0;
    while (ar_count < 8 && guard < HTotal * VTotal) begin @(posedge clk); guard++; end
    check("AR bursts issued", ar_count >= 8);
    check("AR addr[0] is fb base", ar_addr_seen[0] == SIMPLE_FB);
    check("AR len is Beats-1", ar_len_seen[0] == 8'(HAct/4 - 1));
    check("AR size is 8B", ar_size_seen[0] == 3'd3);
    check("AR burst is INCR", ar_burst_seen[0] == 2'b01);

    // timing census over one frame (+ TMDS data-flow smoke: the encoded
    // green channel must toggle many times while pixels stream)
    hs_cnt = 0; vs_cnt = 0; de_cnt = 0; tmds_trans = 0; guard = 0;
    begin
      logic [9:0] g_prev;
      g_prev = tmds_c1_o;
      @(posedge clk);
      while (guard < HTotal * VTotal) begin
        @(posedge clk); #1;
        if (hs_o) hs_cnt++;
        if (vs_o) vs_cnt++;
        if (de_o) de_cnt++;
        if (tmds_c1_o != g_prev) tmds_trans++;
        g_prev = tmds_c1_o;
        guard++;
      end
    end
    check("de count = HAct*VAct", de_cnt == NPIX);
    check("hs count = 96*VTotal", hs_cnt == 96 * VTotal);
    check("vs count = 2*HTotal", vs_cnt == 2 * HTotal);
    check("tmds green channel streams", tmds_trans > 256);

    // --- Phase 2: virtio scanout, 16bpp R5G6B5, new base ---
    scanout_i = '{enabled: 1'b1, res_id: 32'h1, base_addr: 64'(VG_BASE),
                  stride: 32'(128), width: 16'(HAct), height: 16'(VAct),
                  rect_x: 16'h0, rect_y: 16'h0,
                  format: g6lc_apu_vg_pkg::APU_VG_FMT_R5G6B5_UNORM,
                  flush_seq: 16'h0};
    // latch applies on next vs_rise; give it two vsyncs + refetch slack
    wait_vs_rise; wait_vs_rise;
    wait_vs_rise;
    // mark only now: ARs issued after the latch must all use VG_BASE
    ar_mark = ar_count;
    check_frame16("virtio565");
    // ARs after the mark must use VG_BASE
    begin
      int n_new, n_old, i;
      n_new = 0; n_old = 0;
      for (i = ar_mark; i < ar_count && i < AR_MAX; i++) begin
        if (ar_addr_seen[i][31:12] == VG_BASE[31:12]) n_new++;
        else if (ar_addr_seen[i][31:12] == SIMPLE_FB[31:12]) n_old++;
      end
      check("virtio base ARs seen", n_new >= 16);
      check("no stale simplefb ARs after latch", n_old == 0);
    end

    // --- Phase 3: RESOURCE_FLUSH -> display_event on next vsync ---
    ev_seen = 0;
    // Negedge-aligned pulse: guarantees exactly one posedge samples
    // scanout_flush_i=1 (a posedge-aligned set/clear races the always_ff).
    @(negedge clk); scanout_flush_i = 1'b1;
    @(negedge clk); scanout_flush_i = 1'b0;
    // event fires on the next vs_rise; watch ~1.2 frames
    guard = 0;
    while (guard < HTotal * VTotal * 2 && ev_seen == 0) begin
      @(posedge clk); #1;
      if (display_event_o) ev_seen++;
      guard++;
    end
    check("display_event fired once", ev_seen == 1);

    // --- Phase 4: 32bpp BGRX scanout ---
    scanout_i = '{enabled: 1'b1, res_id: 32'h1, base_addr: 64'(B32_BASE),
                  stride: 32'(256), width: 16'(HAct), height: 16'(VAct),
                  rect_x: 16'h0, rect_y: 16'h0,
                  format: g6lc_apu_vg_pkg::APU_VG_FMT_B8G8R8X8_UNORM,
                  flush_seq: 16'h0};
    wait_vs_rise; wait_vs_rise; wait_vs_rise;
    check_line0_32("bgrx32");
    // 32bpp mode must raise ar_len to 255
    begin
      int i, n255;
      n255 = 0;
      for (i = 0; i < ar_count && i < AR_MAX; i++)
        if (ar_len_seen[i] == 8'd255 &&
            ar_addr_seen[i][31:12] == B32_BASE[31:12]) n255++;
      check("32bpp AR len=255 bursts", n255 >= 8);
    end

    // final quiet check on the disabled twin
    check("HdmiEn=0 outputs quiet",
          off_ar_v === 1'b0 && off_hs === 1'b0 && off_vs === 1'b0 &&
          off_de === 1'b0 && off_ev === 1'b0 && off_c0 === 10'h0 &&
          off_c1 === 10'h0 && off_c2 === 10'h0);

    if (errors != 0)
      $fatal(1, "tb_g6lc_hdmi_display_top errors=%0d checks=%0d", errors, checks);
    $display("PASS tb_g6lc_hdmi_display_top checks=%0d errors=0", checks);
    $finish;
  end
endmodule
