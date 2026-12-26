// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Standalone gate for g6lc_apu_xfer (§12.3 phase C, increment 5a of
// architecture/uncore/apu-vulkan-engine.md): vkCmdCopyBuffer /
// vkCmdFillBuffer / vkCmdUpdateBuffer executed by the engine's checked
// DMA pair against a burst-capable AXI aperture model.
//
// Composition: g6lc_apu_objpay + g6lc_apu_objmem + the flat memory
// (the TB stages payload words through ObjPay ALLOC + WRITEs; the
// DUT replays them straight through its own ObjPay port at the
// absolute xf_i.pay_base) + g6lc_apu_xfer + a byte-accurate AXI
// slave over the aperture array apm[].
//
// AXI invariants, always on:
//   * every AW/AR address (and every read-burst beat) inside the
//     aperture window [AB, AB+APB);
//   * <= 3 transactions outstanding (the DUT itself caps at 2: one
//     read burst + one write);
//   * write bursts are single-beat (aw.len == 0, w.last) — the DMA
//     write engine is narrow;
//   * every accepted AW+W answers a B, every AR a complete R burst
//     (balance check after every test).
//
// Coverage:
//   * COPY: >= 200 randomized cases — region count 1..4, sizes
//     0..1024, src/dst offsets sweeping every (mod 8) pair plus
//     fully-random heads/tails, regions crossing 4 KiB, same-buffer
//     and split-buffer operands.  Checked byte-for-byte against a
//     shadow memory over both operand extents.
//   * FILL: explicit size, VK_WHOLE_SIZE tail fill, misaligned
//     dstOffset / size refused before any write beat.
//   * UPDATE: staged pData words from the arena; dataSize % 4 != 0
//     refused.
//   * negatives: region beyond the destination mapping -> FAULT with
//     zero bytes written; overlapping src/dst -> refused before any
//     beat (the W-beat counter must not move).
//   * Enable=0: constant-inactive outputs.

module tb_g6lc_apu_xfer;
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_sh_pkg::*;

  localparam int unsigned PayMemBytes = 1024 * 1024;  // 256Ki words
  localparam int unsigned ObjEntries  = 256;

  localparam logic [63:0] AB   = APU_SHM_BASE;
  localparam int unsigned APW  = 32'h40000;            // 1 MiB / 4 B
  localparam logic [63:0] APB  = 64'(APW) * 4;
  localparam int unsigned MAXCYC = 200_000_000;

  // operand geometry inside the aperture
  localparam int unsigned SRCB = 32'h2000;   // src buffer base offset
  localparam int unsigned DSTB = 32'h8000;   // dst buffer base offset
  localparam int unsigned BUFZ = 32'h2000;   // 8 KiB each
  localparam int unsigned IMGB = 32'h10000;  // image backing (<= 60 KiB)

  logic clk = 0, rst_ni = 0;
  int errors = 0, checks = 0, cases = 0, cycles = 0;
  always #5 clk = ~clk;
  always @(posedge clk) begin
    cycles++;
    if (cycles > MAXCYC) $fatal(1, "timeout");
  end

  task automatic check(input bit ok, input string what);
    checks++;
    if (!ok) begin
      errors++;
      $display("FAIL %s (cycle %0d)", what, cycles);
    end
  endtask

  // ---- DUT ---------------------------------------------------------------
  logic               w_v = 0, w_rdy;
  apu_cmdexec_work_t  work;
  apu_xfer_desc_t     xf;
  logic               done;
  apu_sh_done_t       done_pl;
  logic               xf_busy;
  logic               flush = 0;
  apu_dma_axi_req_t   areq;
  apu_dma_axi_resp_t  arsp;

  // shared ObjPay port: the DUT wins; the TB stages payload only while
  // the engine is idle, and a one-bit owner flop routes the completion
  // (same pattern as tb_g6lc_apu_cmdrec)
  logic            dut_op_v, dut_op_rdy;
  apu_objpay_req_t dut_op_req;
  logic            tb_op_v = 0, tb_op_rdy;
  apu_objpay_req_t tb_op_req = '0;
  logic            tb_own_q = 1'b0;   // the in-flight op is the TB's
  logic            op_v, op_r;
  apu_objpay_req_t op_req;
  logic            op_cv;
  apu_objpay_cpl_t op_c;

  assign op_v       = dut_op_v | tb_op_v;
  assign op_req     = dut_op_v ? dut_op_req : tb_op_req;
  assign dut_op_rdy = dut_op_v & op_r;
  assign tb_op_rdy  = ~dut_op_v & tb_op_v & op_r;

  always_ff @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) tb_own_q <= 1'b0;
    else begin
      if (tb_op_v && tb_op_rdy) tb_own_q <= 1'b1;
      if (op_cv && tb_own_q)    tb_own_q <= 1'b0;
    end
  end

  // objmem plumbing (same as tb_g6lc_apu_cmdrec)
  logic         omp_v, omp_r, omp_rv;
  apu_omp_req_t omp_req;
  apu_omp_rsp_t omp_rsp;
  logic         omtr_r, omtr_rv;
  apu_omt_rsp_t omtr_rsp;
  logic         mp_v, mp_r, mp_rv;
  apu_mp_req_t  mp_req;
  apu_mp_rsp_t  mp_rsp;

  g6lc_apu_objpay #(.Enable(1'b1), .PayMemBytes(PayMemBytes)) i_pay (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .req_valid_i(op_v), .req_ready_o(op_r), .req_i(op_req),
    .cpl_valid_o(op_cv), .cpl_ready_i(1'b1), .cpl_o(op_c),
    .omp_req_valid_o(omp_v), .omp_req_ready_i(omp_r),
    .omp_req_o(omp_req),
    .omp_rsp_valid_i(omp_rv), .omp_rsp_i(omp_rsp));

  g6lc_apu_objmem #(.Enable(1'b1), .ObjEntries(ObjEntries),
                    .PayMemBytes(PayMemBytes),
                    .DirCacheSets(8), .EntCacheLines(8),
                    .PayCacheLines(4)) i_om (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .omt_req_valid_i(1'b0), .omt_req_ready_o(omtr_r),
    .omt_req_i(apu_omt_req_t'(0)),
    .omt_rsp_valid_o(omtr_rv), .omt_rsp_o(omtr_rsp),
    .omp_req_valid_i(omp_v), .omp_req_ready_o(omp_r),
    .omp_req_i(omp_req),
    .omp_rsp_valid_o(omp_rv), .omp_rsp_o(omp_rsp),
    .mp_req_valid_o(mp_v), .mp_req_ready_i(mp_r),
    .mp_req_o(mp_req),
    .mp_rsp_valid_i(mp_rv), .mp_rsp_i(mp_rsp));

  tb_apu_mp_mem #(.N(1), .GMW(1), .APW(0),
                  .PWB(32'(APU_OBJMEM_OFF >> 2)),
                  .PPW(32'((apu_objmem_pay_off(ObjEntries) +
                            64'(PayMemBytes) - APU_OBJMEM_OFF) >> 2) +
                        64))
      i_mem (
    .clk_i(clk), .rst_ni(rst_ni),
    .req_valid_i(mp_v), .req_ready_o(mp_r), .req_i('{mp_req}),
    .rsp_valid_o(mp_rv), .rsp_o('{mp_rsp}));

  g6lc_apu_xfer #(.Enable(1'b1), .ApuCfg(ApuVenus),
                  .FifoDepth(32), .PerfClassEn(1'b1)) i_dut (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .work_valid_i(w_v), .work_ready_o(w_rdy),
    .work_i(work), .xf_i(xf),
    .done_o(done), .done_pl_o(done_pl),
    .op_req_valid_o(dut_op_v), .op_req_ready_i(dut_op_rdy),
    .op_req_o(dut_op_req),
    .op_cpl_valid_i(op_cv && !tb_own_q), .op_cpl_ready_o(),
    .op_cpl_i(op_c),
    .ap_base_i(AB), .flush_i(flush),
    .busy_o(xf_busy),
    .axi_req_o(areq), .axi_rsp_i(arsp));

  // Enable=0 fixture: outputs stay constant-inactive
  logic o_wr, o_dn, o_opv, o_opr, o_bsy;
  apu_objpay_req_t  o_opreq;
  apu_sh_done_t o_pl;
  apu_dma_axi_req_t o_areq;
  g6lc_apu_xfer_fixture #(.Enable(1'b0), .ApuCfg(ApuVenus)) i_off (
    .clk_i(clk), .rst_ni(rst_ni), .testmode_i(1'b0),
    .work_valid_i(w_v), .work_ready_o(o_wr),
    .work_i(work), .xf_i(xf),
    .done_o(o_dn), .done_pl_o(o_pl),
    .op_req_valid_o(o_opv), .op_req_ready_i(1'b0),
    .op_req_o(o_opreq),
    .op_cpl_valid_i(1'b0), .op_cpl_ready_o(o_opr),
    .op_cpl_i(apu_objpay_cpl_t'('0)),
    .ap_base_i(AB), .flush_i(flush),
    .busy_o(o_bsy),
    .axi_req_o(o_areq), .axi_rsp_i('0));

  // ---- aperture memory ---------------------------------------------------
  logic [31:0] apm [APW];
  logic [31:0] epm [APW];              // shadow for byte-for-byte compare

  function automatic logic [7:0] rd8(input logic [63:0] a);
    logic [63:0] o;
    o = a - AB;
    return apm[32'(o >> 2)][8*(o[1:0]) +: 8];
  endfunction
  function automatic logic [7:0] erd8(input int unsigned o);
    return epm[o >> 2][8*(o[1:0]) +: 8];
  endfunction
  function automatic void wr8(input logic [63:0] a, input logic [7:0] d);
    logic [63:0] o;
    o = a - AB;
    apm[32'(o >> 2)][8*(o[1:0]) +: 8] = d;
  endfunction
  function automatic void ewr8(input int unsigned o, input logic [7:0] d);
    epm[o >> 2][8*(o[1:0]) +: 8] = d;
  endfunction

  // ---- AXI4 slave model ----------------------------------------------------
  // window assertion + burst-capable reads + single-beat writes +
  // <=3 outstanding + AW/W/B and AR/R balance
  logic               r_act, r_vld;
  apu_dma_axi_r_chan_t  rch;
  logic [63:0]        r_addr;
  logic [2:0]         r_size;
  int unsigned        r_rem;
  logic               aw_s, w_s, b_vld;
  apu_dma_axi_aw_chan_t waw;
  apu_dma_axi_w_chan_t  ww;
  int unsigned        aw_n = 0, w_n = 0, b_n = 0, ar_n = 0, r_n = 0;
  int unsigned        ar_beats = 0;
  int unsigned        outst = 0;
  int unsigned        rd_wait = 0, axi_rd_dly = 0;
  int unsigned        bytes_wr = 0;

  always_comb begin
    arsp = '0;
    arsp.ar_ready = !r_act && !r_vld;
    arsp.r_valid  = r_vld;
    arsp.r        = rch;
    arsp.aw_ready = !aw_s;
    arsp.w_ready  = !w_s;
    arsp.b_valid  = b_vld;
    arsp.b        = '{id: 4'd1, resp: axi_pkg::RESP_OKAY, user: '0};
  end

  task automatic win_check(input logic [63:0] a, input string tag);
    if (!(a >= AB && a < AB + APB))
      $fatal(1, "AXI %s address %016x outside aperture window", tag, a);
  endtask

  always @(posedge clk or negedge rst_ni) begin
    if (!rst_ni) begin
      r_act <= 0; r_vld <= 0; r_rem <= 0; r_addr <= '0; r_size <= '0;
      aw_s <= 0; w_s <= 0; b_vld <= 0; waw <= '0; ww <= '0;
      rch <= '0; rd_wait <= 0;
    end else begin
      // ---- read channel: one burst in flight ----------------------
      if (areq.ar_valid && arsp.ar_ready) begin
        win_check(areq.ar.addr, "AR");
        if (areq.ar.burst != axi_pkg::BURST_INCR)
          $fatal(1, "AXI: non-INCR read burst");
        r_act   <= 1;
        r_addr  <= areq.ar.addr;
        r_size  <= areq.ar.size;
        r_rem   <= int'(areq.ar.len) + 1;
        rd_wait <= axi_rd_dly;
        ar_n++;
        ar_beats += int'(areq.ar.len) + 1;
        outst++;
        if (outst > 3)
          $fatal(1, "AXI: outstanding bound %0d > 3", outst);
      end
      if (r_act && !r_vld) begin
        if (rd_wait != 0) rd_wait <= rd_wait - 1;
        else begin
          win_check(r_addr & ~64'h7, "R");
          rch <= '0;
          rch.id   <= '0;
          rch.resp <= axi_pkg::RESP_OKAY;
          rch.last <= r_rem == 1;
          for (int b = 0; b < 8; b++)
            rch.data[8*b +: 8] <= rd8((r_addr & ~64'h7) + 64'(b));
          r_vld <= 1;
        end
      end
      if (r_vld && areq.r_ready) begin
        r_vld <= 0;
        r_n++;
        r_addr <= r_addr + (64'd1 << r_size);
        if (r_rem <= 1) begin
          r_act <= 0;
          outst--;
        end else r_rem <= r_rem - 1;
      end

      // ---- write channel: single-beat writes; W may precede AW ----
      if (areq.aw_valid && arsp.aw_ready) begin
        win_check(areq.aw.addr, "AW");
        if (areq.aw.len != 0)
          $fatal(1, "AXI: write burst len %0d (engine is narrow)",
                 areq.aw.len);
        aw_s <= 1; waw <= areq.aw;
        aw_n++;
        outst++;
        if (outst > 3)
          $fatal(1, "AXI: outstanding bound %0d > 3", outst);
      end
      if (areq.w_valid && arsp.w_ready) begin
        if (!areq.w.last) $fatal(1, "AXI: multi-beat write");
        w_s <= 1; ww <= areq.w;
        w_n++;
      end
      if (aw_s && w_s && !b_vld) begin
        for (int b = 0; b < 8; b++)
          if (ww.strb[b]) begin
            wr8((waw.addr & ~64'h7) + 64'(b), ww.data[8*b +: 8]);
            bytes_wr++;
          end
        b_vld <= 1;
      end
      if (b_vld && areq.b_ready) begin
        b_vld <= 0; aw_s <= 0; w_s <= 0;
        b_n++;
        outst--;
      end
    end
  end

  task automatic axi_balance(input string where);
    check(aw_n == w_n && w_n == b_n,
          $sformatf("%s: write balance aw=%0d w=%0d b=%0d",
                    where, aw_n, w_n, b_n));
    check(ar_beats == r_n,
          $sformatf("%s: read balance beats=%0d r=%0d",
                    where, ar_beats, r_n));
  endtask

  // ---- ObjPay staging -----------------------------------------------------
  // Payload words live at an absolute PayMem extent; xf.pay_base gets
  // the ALLOC-returned base.
  logic [31:0]      stage_w [1024];
  apu_objpay_cpl_t  tc;
  int unsigned      pb;

  // one TB-direct ObjPay op (staging only ever runs while the engine
  // is idle)
  task automatic tb_op(input apu_objpay_op_e o, input logic [31:0] a,
                       input logic [31:0] w, input logic [31:0] d);
    int mark = cycles;
    @(negedge clk);
    while (dut_op_v || !op_r) @(negedge clk);
    tb_op_v   = 1'b1;
    tb_op_req = '{op: o, addr: a, words: w, wdata: d};
    @(posedge clk);
    @(negedge clk); tb_op_v = 1'b0;
    while (!(op_cv && tb_own_q)) begin
      @(negedge clk);
      if (cycles - mark > 100000) $fatal(1, "tb_op stuck");
    end
    tc = op_c;
    @(posedge clk); @(negedge clk);
  endtask

  // ALLOC n payload words and copy stage_w[0..n-1] into the extent;
  // returns the absolute PayMem word address via base
  task automatic stage(input int unsigned n, output int unsigned base);
    tb_op(APU_OBJPAY_OP_ALLOC, 0, 32'(n), 0);
    check(tc.status == APU_OBJPAY_OK, "stage alloc OK");
    base = tc.base;
    for (int i = 0; i < int'(n); i++)
      tb_op(APU_OBJPAY_OP_WRITE, 32'(base) + 32'(i), 0, stage_w[i]);
  endtask

  // ---- work issue -------------------------------------------------------------
  task automatic issue(input apu_xfer_desc_t x, input logic [31:0] pat,
                       output apu_sh_done_t pl);
    int mark = cycles;
    work = '0;
    work.ctype = x.op == APU_XFER_OP_COPY
                 ? 32'(APU_VN_TYPE_VK_CMD_COPY_BUFFER_EXT) :
                 x.op == APU_XFER_OP_FILL
                 ? 32'(APU_VN_TYPE_VK_CMD_FILL_BUFFER_EXT)
                 : 32'(APU_VN_TYPE_VK_CMD_UPDATE_BUFFER_EXT);
    work.rec.ctype  = work.ctype;
    work.rec.imm[0] = pat;
    @(negedge clk);
    xf  = x;
    w_v = 1'b1;
    @(posedge clk);
    while (!w_rdy) begin
      @(posedge clk);
      if (cycles - mark > 100000)
        $fatal(1, "issue: work not accepted");
    end
    @(negedge clk);
    w_v = 1'b0;
    while (!done) begin
      @(negedge clk);
      if (cycles - mark > 2000000)
        $fatal(1, "issue: done never arrived (busy=%b)", xf_busy);
    end
    pl = done_pl;
  endtask

  // ---- memory helpers -----------------------------------------------------------
  task automatic fill_src(input int unsigned base, input int unsigned n,
                          input int unsigned sd);
    for (int i = 0; i < int'(n); i++) begin
      automatic logic [7:0] v = 8'((sd * 31 + i * 7 + (i >> 4)) & 8'hff);
      wr8(AB + 64'(base + i), v);
      ewr8(base + i, v);
    end
  endtask
  task automatic poison(input int unsigned base, input int unsigned n);
    for (int i = 0; i < int'(n); i++) begin
      wr8(AB + 64'(base + i), 8'hA5);
      ewr8(base + i, 8'hA5);
    end
  endtask
  // compare aperture vs shadow over [lo, hi); one check per range with
  // the first mismatch reported
  task automatic cmp_range(input int unsigned lo, input int unsigned hi,
                           input string what);
    int bad = -1;
    for (int i = int'(lo); i < int'(hi); i++)
      if (bad < 0 && rd8(AB + 64'(i)) != erd8(i)) bad = i;
    check(bad < 0,
          $sformatf("%s: byte %05x exp %02x got %02x", what, bad,
                    bad < 0 ? 8'h0 : erd8(bad),
                    bad < 0 ? 8'h0 : rd8(AB + 64'(bad))));
  endtask

  // write a deterministic texel pattern into every texel byte of an image
  // (all layers/mips) in BOTH the aperture and the epm shadow; pitch
  // padding is left at whatever poison set.
  task automatic fill_img(input apu_xfer_img_t im, input int unsigned sd);
    int bpp;
    bpp = APU_VN_IMG_BPP[im.fmt[5:0]];
    for (int l = 0; l < int'(im.layers); l++)
      for (int m = 0; m < int'(im.mips); m++) begin
        int wm, hm, pit, moff;
        wm   = (im.w >> m) == 0 ? 1 : (im.w >> m);
        hm   = (im.h >> m) == 0 ? 1 : (im.h >> m);
        pit  = m_pitch(im, m);
        moff = m_mip_off(im, m);
        for (int y = 0; y < hm; y++)
          for (int x = 0; x < wm; x++)
            for (int b = 0; b < bpp; b++) begin
              automatic logic [7:0] v =
                8'((sd*31 + x*7 + y*13 + m*17 + l*29 + b*3) & 8'hff);
              wr8(AB + 64'(im.base + l*im.layer_bytes + moff +
                           y*pit + x*bpp + b), v);
              ewr8(im.base + l*im.layer_bytes + moff +
                   y*pit + x*bpp + b, v);
            end
      end
  endtask

  // ---- COPY driver ------------------------------------------------------------
  task automatic run_copy(input int unsigned nreg,
                          input logic [63:0] soff [], doff [], sz [],
                          input bit same_map,
                          output apu_sh_done_t pl);
    for (int r = 0; r < int'(nreg); r++) begin
      stage_w[6*r+0] = soff[r][31:0];
      stage_w[6*r+1] = soff[r][63:32];
      stage_w[6*r+2] = doff[r][31:0];
      stage_w[6*r+3] = doff[r][63:32];
      stage_w[6*r+4] = sz[r][31:0];
      stage_w[6*r+5] = sz[r][63:32];
    end
    stage(6*int'(nreg), pb);
    issue('{op: APU_XFER_OP_COPY, pay_base: 32'(pb),
           regions: 16'(nreg),
           src_base: SRCB, src_size: BUFZ,
           dst_base: same_map ? SRCB : DSTB, dst_size: BUFZ, img0: '0, img1: '0},
          '0, pl);
  endtask

  // ---- image CLEAR ------------------------------------------------------------
  // Dev-format ids (APU_VN_IMG_BPP index): 2=RGBA8_UNORM 3=RGBA8_SRGB
  // 6=RGBA16F 7=R32_SFLOAT 10=R32_UINT.  The model helpers below are the
  // same bit-level arithmetic as the RTL conversion functions; the
  // Python golden independently re-derives them for the vgsys sessions.
  // These mirror the DUT's f_f32_u8 / f_f32_l16 / f_f32_f16 and the
  // XSrEnc search rule (nearest LUT entry, ties upward) verbatim.
  function automatic logic [7:0] m_f32_u8(input logic [31:0] f);
    logic [39:0] p; logic [8:0] sh;
    p  = 40'({1'b1, f[22:0]}) * 40'd255;
    sh = 9'd150 - {1'b0, f[30:23]};
    if (f[31])              return 8'h00;
    if (f[30:23] >= 8'd127) return 8'hff;
    return 8'((p + (40'h1 << (sh - 9'd1))) >> sh);
  endfunction
  function automatic logic [15:0] m_f32_l16(input logic [31:0] f);
    logic [47:0] p; logic [8:0] sh;
    p  = 48'({1'b1, f[22:0]}) * 48'd65535;
    sh = 9'd150 - {1'b0, f[30:23]};
    if (f[31])              return 16'h0000;
    if (f[30:23] >= 8'd127) return 16'hffff;
    return 16'((p + (48'h1 << (sh - 9'd1))) >> sh);
  endfunction
  // fp32 -> UNORM16 mirror of the RTL f_f32_u16 (D16_UNORM depth)
  function automatic logic [15:0] m_f32_u16(input logic [31:0] f);
    logic [39:0] p; logic [8:0] sh;
    p  = 40'({1'b1, f[22:0]}) * 40'd65535;
    sh = 9'd150 - {1'b0, f[30:23]};
    if (f[31])              return 16'h0000;
    if (f[30:23] == 8'h00)  return 16'h0000;
    if (f[30:23] >= 8'd127) return 16'hFFFF;
    return 16'((p + (40'h1 << (sh - 9'd1))) >> sh);
  endfunction
  function automatic logic [7:0] m_srgb(input logic [15:0] lin);
    int flo; logic [15:0] flut, lup;
    flo = 0;
    /* verilator lint_off UNSIGNED */
    for (int i = 0; i < 256; i++)
      if (g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[i] <= lin) flo = i;
    /* verilator lint_on UNSIGNED */
    if (flo == 255) return 8'd255;
    flut = g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[flo];
    lup  = g6lc_apu_srgb_pkg::APU_SRGB_TO_LIN[flo + 1];
    if (17'(lup) - 17'(lin) > 17'(lin) - 17'(flut))
      return 8'(flo);
    return 8'(flo + 1);
  endfunction
  function automatic logic [15:0] m_f32_f16(input logic [31:0] f);
    logic s; logic [7:0] e; logic [10:0] mr; logic [9:0] sh;
    logic [23:0] m, msh, half;
    s = f[31]; e = f[30:23];
    if (e == 8'hff)
      return {s, 5'h1f, |f[22:0] ? 10'h1 : 10'h0};
    if (e >= 8'd143) return {s, 5'h1f, 10'h0};
    if (e < 8'd102)  return {s, 15'h0};
    m = {1'b1, f[22:0]};
    if (e >= 8'd113) begin
      mr = {1'b0, f[22:13]} +
           (f[12] && (|f[11:0] || f[13]) ? 11'd1 : 11'd0);
      return {s, 15'({5'(e - 8'd112), 10'h0} + {4'h0, mr})};
    end
    sh   = 10'(8'd126 - e);
    half = 24'h1 << (sh - 10'd1);
    msh  = m >> sh;
    if ((m & half) != 24'h0 &&
        ((m & (half - 24'h1)) != 24'h0 || msh[0]))
      msh = msh + 24'd1;
    return {s, 15'(msh[10:0])};
  endfunction

  // model CLEAR color -> packed texel word pattern (bpp bytes), comp j
  // occupies byte j; mirrors the RTL selection on APU_VN_IMG_ATTR
  // (uint/flt -> raw union word, half -> f32->f16, sRGB -> LUT encode
  // on colour comps only, else UNORM8; BGRA swaps comps 0/2)
  function automatic logic [127:0] m_clear_pat(
      input logic [7:0] fmt, input logic [31:0] cw [4]);
    logic [7:0] at; logic [127:0] tex; int nc, cb;
    at = APU_VN_IMG_ATTR[fmt[5:0]];
    nc = at[2:0] + 1;
    cb = 8 * APU_VN_IMG_BPP[fmt[5:0]] / nc;
    tex = '0;
    for (int c = 0; c < nc; c++) begin
      int           cj;
      logic         alpha;
      logic [127:0] cv;
      alpha = nc == 4 && c == 3;
      if (at[3] || at[4])        cv = 128'(cw[c]) & ((128'h1 << cb) - 128'h1);
      else if (at[5])            cv = 128'(32'(m_f32_f16(cw[c])));
      else if (at[7] && !alpha)  cv = 128'(32'(m_srgb(m_f32_l16(cw[c]))));
      else                       cv = 128'(32'(m_f32_u8(cw[c])));
      cj = (at[6] && c < 3) ? 2 - c : c;
      tex |= cv << (cj * cb);
    end
    return tex;
  endfunction

  // device layout helpers: pitch_m = align(w_m*bpp, 64), mip_off is the
  // prefix sum, layer_bytes the total
  function automatic int unsigned m_mip_off(
      input apu_xfer_img_t im, input int m);
    int unsigned o; int wp;
    o = 0;
    for (int i = 0; i < m; i++) begin
      wp = ((im.w >> i) == 0 ? 1 : (im.w >> i)) * APU_VN_IMG_BPP[im.fmt[5:0]];
      wp = (wp + 63) & ~63;
      o += wp * ((im.h >> i) == 0 ? 1 : (im.h >> i));
    end
    return o;
  endfunction
  function automatic int unsigned m_pitch(
      input apu_xfer_img_t im, input int m);
    int unsigned wp;
    wp = ((im.w >> m) == 0 ? 1 : (im.w >> m)) * APU_VN_IMG_BPP[im.fmt[5:0]];
    return (wp + 63) & ~63;
  endfunction

  // apply a CLEAR range set to the epm shadow
  task automatic m_apply_clear(input apu_xfer_img_t im,
                               input logic [31:0] cw [4],
                               input int unsigned nr,
                               input logic [31:0] rg []);
    logic [127:0] tex; int bpp;
    tex = m_clear_pat(im.fmt, cw);
    bpp = APU_VN_IMG_BPP[im.fmt[5:0]];
    for (int r = 0; r < int'(nr); r++) begin
      int asp, bm, lc, bl, nl;
      asp = rg[5*r+0][7:0]; bm = rg[5*r+1]; lc = rg[5*r+2];
      bl  = rg[5*r+3];      nl = rg[5*r+4];
      for (int l = bl; l < bl + nl; l++)
        for (int m = bm; m < bm + lc; m++) begin
          int unsigned wm, hm, pit;
          wm  = (im.w >> m) == 0 ? 1 : (im.w >> m);
          hm  = (im.h >> m) == 0 ? 1 : (im.h >> m);
          pit = m_pitch(im, m);
          for (int y = 0; y < hm; y++)
            for (int x = 0; x < wm; x++)
              for (int b = 0; b < bpp; b++)
                ewr8(im.base + l * im.layer_bytes + m_mip_off(im, m) +
                     y * pit + x * bpp + b, tex[8*b +: 8]);
        end
    end
  endtask

  // stage 4 color words + nr 5-word ranges, then issue CLEARI
  task automatic run_clear(input apu_xfer_img_t im,
                           input logic [31:0] cw [4],
                           input int unsigned nr,
                           input logic [31:0] rg [],
                           output apu_sh_done_t pl);
    for (int i = 0; i < 4; i++) stage_w[i] = cw[i];
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 5; w++) stage_w[4 + 5*r + w] = rg[5*r + w];
    stage(4 + 5*int'(nr), pb);
    issue('{op: APU_XFER_OP_CLEARI, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: '0, src_size: '0,
           dst_base: '0, dst_size: '0, img0: im, img1: '0}, '0, pl);
  endtask

  // depth-stencil CLEAR model: fmt 13 (D16_UNORM) stores the packed
  // UNORM16 texel, fmt 12 (D32_SFLOAT) the raw fp32 depth bits
  task automatic m_apply_dclear(input apu_xfer_img_t im,
                                input logic [31:0] depth,
                                input int unsigned nr,
                                input logic [31:0] rg []);
    logic [127:0] tex; int bpp;
    bpp = APU_VN_IMG_BPP[im.fmt[5:0]];
    tex = bpp == 2 ? {8{m_f32_u16(depth)}} : {4{depth}};
    for (int r = 0; r < int'(nr); r++) begin
      int asp, bm, lc, bl, nl;
      asp = rg[5*r+0][7:0]; bm = rg[5*r+1]; lc = rg[5*r+2];
      bl  = rg[5*r+3];      nl = rg[5*r+4];
      for (int l = bl; l < bl + nl; l++)
        for (int m = bm; m < bm + lc; m++) begin
          int unsigned wm, hm, pit;
          wm  = (im.w >> m) == 0 ? 1 : (im.w >> m);
          hm  = (im.h >> m) == 0 ? 1 : (im.h >> m);
          pit = m_pitch(im, m);
          for (int y = 0; y < hm; y++)
            for (int x = 0; x < wm; x++)
              for (int b = 0; b < bpp; b++)
                ewr8(im.base + l * im.layer_bytes + m_mip_off(im, m) +
                     y * pit + x * bpp + b, tex[8*b +: 8]);
        end
    end
  endtask

  // stage ONLY the nr 5-word ranges (depth rides the descriptor:
  // src_base=depth fp32, src_size=stencil, dst_size[0]=flag)
  task automatic run_dclear(input apu_xfer_img_t im,
                            input logic [31:0] depth,
                            input logic [31:0] stencil,
                            input int unsigned nr,
                            input logic [31:0] rg [],
                            output apu_sh_done_t pl);
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 5; w++) stage_w[5*r + w] = rg[5*r + w];
    stage(5*int'(nr), pb);
    issue('{op: APU_XFER_OP_CLEARI, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: depth, src_size: stencil,
           dst_base: '0, dst_size: 32'd1, img0: im, img1: '0}, '0, pl);
  endtask

  // ---- B2I / I2B drivers ------------------------------------------------------
  // payload words per region: {bo u64, rl, ih, asp, mip, baseLayer,
  // layerCount, off.xyz, ext.whd} = 14 words
  task automatic run_b2i(input apu_xfer_img_t im,
                         input logic [63:0] bb, bs,
                         input int unsigned nr,
                         input logic [31:0] rg [],
                         output apu_sh_done_t pl);
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 14; w++) stage_w[14*r + w] = rg[14*r + w];
    stage(14*int'(nr), pb);
    issue('{op: APU_XFER_OP_B2I, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: bb[31:0], src_size: bs[31:0],
           dst_base: '0, dst_size: '0, img0: im, img1: '0}, '0, pl);
  endtask
  task automatic run_i2b(input apu_xfer_img_t im,
                         input logic [63:0] bb, bs,
                         input int unsigned nr,
                         input logic [31:0] rg [],
                         output apu_sh_done_t pl);
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 14; w++) stage_w[14*r + w] = rg[14*r + w];
    stage(14*int'(nr), pb);
    issue('{op: APU_XFER_OP_I2B, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: '0, src_size: '0,
           dst_base: bb[31:0], dst_size: bs[31:0], img0: im, img1: '0},
          '0, pl);
  endtask

  // ---- I2I / BLIT -------------------------------------------------------------
  // element-wise image->image copy on the epm shadow.  I2I region = 17 words
  // {srcSub{asp,mip,bsl,bsc}, srcOff{x,y,z}, dstSub{asp,mip,bdl,bdc},
  //  dstOff{x,y,z}, ext{x,y,z}}; dst[dstOff+i] = src[srcOff+i].
  task automatic m_apply_i2i(input apu_xfer_img_t s, input apu_xfer_img_t d,
                             input int unsigned nr, input logic [31:0] rg []);
    int bpp;
    bpp = APU_VN_IMG_BPP[s.fmt[5:0]];
    for (int r = 0; r < int'(nr); r++) begin
      int sm, dm, sbl, sbc, dbl, dbc, sx, sy, dx, dy, ex, ey;
      int spit, dpit, smoff, dmoff;
      sm   = rg[17*r+1];  dm   = rg[17*r+8];
      sbl  = rg[17*r+2];  sbc  = rg[17*r+3];
      dbl  = rg[17*r+9];  dbc  = rg[17*r+10];
      sx   = rg[17*r+4];  sy   = rg[17*r+5];
      dx   = rg[17*r+11]; dy   = rg[17*r+12];
      ex   = rg[17*r+14]; ey   = rg[17*r+15];
      spit = m_pitch(s, sm); smoff = m_mip_off(s, sm);
      dpit = m_pitch(d, dm); dmoff = m_mip_off(d, dm);
      for (int l = 0; l < sbc; l++)
        for (int y = 0; y < ey; y++)
          for (int x = 0; x < ex; x++)
            for (int b = 0; b < bpp; b++)
              ewr8(d.base + (dbl+l)*d.layer_bytes + dmoff +
                   (dy+y)*dpit + (dx+x)*bpp + b,
                   erd8(s.base + (sbl+l)*s.layer_bytes + smoff +
                        (sy+y)*spit + (sx+x)*bpp + b));
    end
  endtask

  task automatic run_i2i(input apu_xfer_img_t s, input apu_xfer_img_t d,
                         input int unsigned nr, input logic [31:0] rg [],
                         output apu_sh_done_t pl);
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 17; w++) stage_w[17*r + w] = rg[17*r + w];
    stage(17*int'(nr), pb);
    issue('{op: APU_XFER_OP_I2I, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: '0, src_size: '0,
           dst_base: '0, dst_size: '0, img0: s, img1: d}, '0, pl);
  endtask

  // VkImageBlit region = 20 words {srcSub{4}, srcOff0{3}, srcOff1{3},
  // dstSub{4}, dstOff0{3}, dstOff1{3}}.  NEAREST: unscaled (src ext ==
  // dst ext) is the I2I copy; scaled maps each dst texel to
  // src[srcOff0 + (d-dstOff0)*srcExt/dstExt] (floor).
  task automatic m_apply_blit(input apu_xfer_img_t s, input apu_xfer_img_t d,
                              input int unsigned nr, input logic [31:0] rg []);
    int bpp;
    bpp = APU_VN_IMG_BPP[s.fmt[5:0]];
    for (int r = 0; r < int'(nr); r++) begin
      int sm, dm, sbl, sbc, dbl, dbc;
      int sx0, sy0, sx1, sy1, dx0, dy0, dx1, dy1;
      int sex, sey, dex, dey, spit, dpit, smoff, dmoff;
      sm   = rg[20*r+1];  dm   = rg[20*r+11];
      sbl  = rg[20*r+2];  sbc  = rg[20*r+3];
      dbl  = rg[20*r+12]; dbc  = rg[20*r+13];
      sx0  = rg[20*r+4];  sy0  = rg[20*r+5];
      sx1  = rg[20*r+7];  sy1  = rg[20*r+8];
      dx0  = rg[20*r+14]; dy0  = rg[20*r+15];
      dx1  = rg[20*r+17]; dy1  = rg[20*r+18];
      sex  = sx1 - sx0;  sey  = sy1 - sy0;
      dex  = dx1 - dx0;  dey  = dy1 - dy0;
      spit = m_pitch(s, sm); smoff = m_mip_off(s, sm);
      dpit = m_pitch(d, dm); dmoff = m_mip_off(d, dm);
      for (int l = 0; l < sbc; l++)
        for (int yy = 0; yy < dey; yy++)
          for (int xx = 0; xx < dex; xx++) begin
            int mx, my;
            // NEAREST source texel for dst (dx0+xx, dy0+yy)
            mx = sx0 + ((xx * sex) / dex);
            my = sy0 + ((yy * sey) / dey);
            for (int b = 0; b < bpp; b++)
              ewr8(d.base + (dbl+l)*d.layer_bytes + dmoff +
                   (dy0+yy)*dpit + (dx0+xx)*bpp + b,
                   erd8(s.base + (sbl+l)*s.layer_bytes + smoff +
                        my*spit + mx*bpp + b));
          end
    end
  endtask

  task automatic run_blit(input apu_xfer_img_t s, input apu_xfer_img_t d,
                          input int unsigned nr, input logic [31:0] rg [],
                          output apu_sh_done_t pl);
    for (int r = 0; r < int'(nr); r++)
      for (int w = 0; w < 20; w++) stage_w[20*r + w] = rg[20*r + w];
    stage(20*int'(nr), pb);
    issue('{op: APU_XFER_OP_BLIT, pay_base: 32'(pb),
           regions: 16'(nr),
           src_base: '0, src_size: '0,
           dst_base: '0, dst_size: '0, img0: s, img1: d}, '0, pl);
  endtask

  // ---- main sequence -----------------------------------------------------------
  apu_sh_done_t pl;
  int unsigned  seed = 32'h5eed_0001;
  int unsigned  ncases = 0;
  logic [63:0]  so [], do_ [], sz [];
  int unsigned  copy_ok = 0;
  int unsigned  wmark, cycles_mark;

  initial begin
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("cases=%d", ncases));
    if (ncases == 0) ncases = 240;
    for (int i = 0; i < int'(APW); i++) begin apm[i] = '0; epm[i] = '0; end
    repeat (8) @(posedge clk);
    rst_ni = 1'b1;
    repeat (4) @(posedge clk);

    // ============ directed: 1 KiB aligned copy (perf datum) =============
    cases++;
    poison(SRCB, BUFZ); poison(DSTB, BUFZ);
    fill_src(SRCB, 1024, 3);
    so = new[1]; do_ = new[1]; sz = new[1];
    so[0] = 0; do_[0] = 0; sz[0] = 1024;
    for (int i = 0; i < 1024; i++) ewr8(DSTB + i, erd8(SRCB + i));
    cycles_mark = cycles;
    run_copy(1, so, do_, sz, 0, pl);
    $display("COPY1K cycles=%0d", cycles - cycles_mark);
    check(pl.code == APU_SH_DONE_OK, "copy1k done code");
    cmp_range(DSTB, DSTB + 1024, "copy1k dst");
    cmp_range(DSTB + 1024, DSTB + 1088, "copy1k guard");
    cmp_range(SRCB, SRCB + 1024, "copy1k src");
    axi_balance("copy1k");

    // ============ directed: whole-buffer odd extent ====================
    // dEQP-VK.memory.binding.*.buffer_1048577 shape: ONE region copying
    // an entire buffer whose size is 1 mod 4 — every chunk and 4 KiB
    // page boundary is crossed and the last chunk is a single byte
    cases++;
    poison(SRCB, BUFZ); poison(DSTB, BUFZ);
    fill_src(SRCB, BUFZ - 1, 5);
    so = new[1]; do_ = new[1]; sz = new[1];
    so[0] = 0; do_[0] = 0; sz[0] = 64'(BUFZ - 1);
    for (int i = 0; i < int'(BUFZ) - 1; i++) ewr8(DSTB + i, erd8(SRCB + i));
    run_copy(1, so, do_, sz, 0, pl);
    check(pl.code == APU_SH_DONE_OK, "copyodd done code");
    cmp_range(DSTB, DSTB + BUFZ, "copyodd dst (incl. last-byte guard)");
    axi_balance("copyodd");

    // ============ randomized COPY =====================================
    for (int c = 0; c < int'(ncases); c++) begin
      automatic int unsigned nreg;
      automatic bit same_map;
      cases++;
      same_map = (c % 7 == 3);            // every 7th: one mapping
      nreg = 1 + ($urandom(seed + c) % 4);
      so = new[nreg]; do_ = new[nreg]; sz = new[nreg];
      for (int r = 0; r < int'(nreg); r++) begin
        automatic int unsigned soff, doff, mx, n;
        // sweep every (mod 8) src/dst pair across the first 64 cases
        if (c < 64) begin
          soff = (c & 7) + (($urandom(seed + c*31 + r) % 128) & ~32'h7);
          doff = ((c >> 3) & 7) +
                 (($urandom(seed + c*17 + r) % 128) & ~32'h7);
        end else if (c % 11 == 4) begin
          // page-crossing sources and destinations
          soff = 4096 - 40 + ($urandom(seed + c*13 + r) % 32);
          doff = 4096 - 24 + ($urandom(seed + c*19 + r) % 32);
        end else begin
          soff = $urandom(seed + c*29 + r) % BUFZ;
          doff = $urandom(seed + c*23 + r) % BUFZ;
        end
        mx = BUFZ - soff < BUFZ - doff ? BUFZ - soff : BUFZ - doff;
        n  = mx == 0 ? 0 :
             $urandom(seed + c*37 + r*3) % (mx > 1024 ? 1025 : mx + 1);
        if (c % 13 == 5) n = 0;           // a sprinkling of size-0
        if (same_map) begin : blk_samemap
          // Vulkan union rule: union(src) must not intersect
          // union(dst) — the engine checks every src/dst pair, so the
          // TB must keep the committed extents disjoint too
          // Vlt 5.008 double-links a `do begin end while` body (self-
          // duplicate block); the while form keeps the same trip count.
          automatic bit bad = 1'b1;
          automatic int unsigned tries = 0;
          while (bad && tries < 8) begin : blk_retry
            bad = 1'b0;
            if (n != 0) begin : blk_overlap
              if (doff < soff + n && soff < doff + n) bad = 1'b1;
              for (int k = 0; k < int'(r); k++) begin : blk_prevregs
                if (soff < int'(do_[k]) + int'(sz[k]) &&
                    int'(do_[k]) < soff + n) bad = 1'b1;
                if (doff < int'(so[k]) + int'(sz[k]) &&
                    int'(so[k]) < doff + n) bad = 1'b1;
              end
            end
            if (bad) begin : blk_reseed
              tries++;
              doff = $urandom(seed + c*101 + r*7 + tries) % BUFZ;
              if (doff + n > BUFZ) n = BUFZ - doff;
            end
          end
          if (bad) n = 0;
        end
        so[r] = 64'(soff); do_[r] = 64'(doff); sz[r] = 64'(n);
      end
      fill_src(SRCB, BUFZ, 100 + c);
      if (!same_map) poison(DSTB, BUFZ);
      // expected shadow: apply the regions in order (Vulkan's
      // no-overlap rule makes the in-order apply exact)
      for (int r = 0; r < int'(nreg); r++)
        for (int i = 0; i < int'(sz[r]); i++)
          ewr8((same_map ? SRCB : DSTB) + int'(do_[r]) + i,
               erd8(SRCB + int'(so[r]) + i));
      run_copy(nreg, so, do_, sz, same_map, pl);
      check(pl.code == APU_SH_DONE_OK,
            $sformatf("copy case %0d done code %0d", c, pl.code));
      if (pl.code == APU_SH_DONE_OK) copy_ok++;
      if (same_map)
        cmp_range(SRCB, SRCB + BUFZ, $sformatf("copy %0d same-buf", c));
      else begin
        cmp_range(DSTB, DSTB + BUFZ, $sformatf("copy %0d dst", c));
        cmp_range(SRCB, SRCB + BUFZ, $sformatf("copy %0d src", c));
      end
      axi_balance($sformatf("copy %0d", c));
    end
    check(copy_ok == int'(ncases), "all randomized copies DONE_OK");

    // ============ FILL =================================================
    cases++;
    stage_w[0] = 32'h40; stage_w[1] = 0;          // dstOffset = 64
    stage_w[2] = 32'h200; stage_w[3] = 0;         // size = 512
    stage(4, pb);
    poison(DSTB, BUFZ);
    for (int i = 64; i < 64 + 512; i++) ewr8(DSTB + i, 8'h5A);
    issue('{op: APU_XFER_OP_FILL, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, 32'h5A5A_5A5A, pl);
    check(pl.code == APU_SH_DONE_OK, "fill done code");
    cmp_range(DSTB, DSTB + BUFZ, "fill");
    axi_balance("fill");

    // VK_WHOLE_SIZE tail
    cases++;
    stage_w[0] = 32'h1FF0; stage_w[1] = 0;
    stage_w[2] = 32'hFFFF_FFFF; stage_w[3] = 32'hFFFF_FFFF;
    stage(4, pb);
    poison(DSTB, BUFZ);
    for (int i = 32'h1FF0; i < int'(BUFZ); i++) ewr8(DSTB + i, 8'hC3);
    issue('{op: APU_XFER_OP_FILL, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, 32'hC3C3_C3C3, pl);
    check(pl.code == APU_SH_DONE_OK, "fill WHOLE done code");
    cmp_range(DSTB, DSTB + BUFZ, "fill WHOLE");
    axi_balance("fill-whole");

    // VK_WHOLE_SIZE over a remainder that is not a multiple of 4: the
    // spec fills the nearest smaller multiple of 4 and leaves the tail
    // bytes untouched (CTS fill_buffer_vk_whole_size_N_extra_bytes)
    for (int extra = 1; extra <= 3; extra++) begin
      cases++;
      stage_w[0] = 32'h1FF0; stage_w[1] = 0;
      stage_w[2] = 32'hFFFF_FFFF; stage_w[3] = 32'hFFFF_FFFF;
      stage(4, pb);
      poison(DSTB, BUFZ);
      for (int i = 32'h1FF0; i < int'(BUFZ) - 4; i++) ewr8(DSTB + i, 8'hD7);
      issue('{op: APU_XFER_OP_FILL, pay_base: 32'(pb),
             regions: '0, src_base: '0, src_size: '0,
             dst_base: DSTB, dst_size: BUFZ - 4 + 32'(extra), img0: '0, img1: '0},
            32'hD7D7_D7D7, pl);
      check(pl.code == APU_SH_DONE_OK,
            $sformatf("fill WHOLE +%0d extra done code", extra));
      cmp_range(DSTB, DSTB + BUFZ, $sformatf("fill WHOLE +%0d extra", extra));
      axi_balance($sformatf("fill-whole-extra%0d", extra));
    end

    // misaligned dstOffset -> FAULT, zero bytes written
    cases++;
    stage_w[0] = 32'h42; stage_w[1] = 0;
    stage_w[2] = 32'h100; stage_w[3] = 0;
    stage(4, pb);
    poison(DSTB, BUFZ);
    wmark = w_n;
    issue('{op: APU_XFER_OP_FILL, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, 32'hAAAA_AAAA, pl);
    check(pl.code == APU_SH_DONE_FAULT, "fill misaligned dstOff FAULT");
    check(w_n == wmark, "fill misaligned: zero W beats");
    cmp_range(DSTB, DSTB + BUFZ, "fill misaligned guard");

    // misaligned size -> FAULT
    cases++;
    stage_w[0] = 32'h0; stage_w[1] = 0;
    stage_w[2] = 32'h102; stage_w[3] = 0;
    stage(4, pb);
    poison(DSTB, BUFZ);
    wmark = w_n;
    issue('{op: APU_XFER_OP_FILL, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, 32'hBBBB_BBBB, pl);
    check(pl.code == APU_SH_DONE_FAULT, "fill misaligned size FAULT");
    check(w_n == wmark, "fill misaligned size: zero W beats");

    // ============ UPDATE ===============================================
    cases++;
    stage_w[0] = 32'h80; stage_w[1] = 0;          // dstOffset = 128
    stage_w[2] = 32'd64; stage_w[3] = 0;          // dataSize = 64
    for (int i = 0; i < 16; i++)
      stage_w[4 + i] = 32'hD00D_0000 + 32'(i);
    stage(4 + 16, pb);
    poison(DSTB, BUFZ);
    for (int i = 0; i < 64; i++)
      ewr8(DSTB + 128 + i,
           8'((32'hD00D_0000 + 32'(i >> 2)) >> (8 * (i & 3))));
    issue('{op: APU_XFER_OP_UPDATE, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, '0, pl);
    check(pl.code == APU_SH_DONE_OK, "update done code");
    cmp_range(DSTB, DSTB + BUFZ, "update");
    axi_balance("update");

    // 4080 bytes spans many 64-word payload chunks.  The sync CTS
    // update is 16 KiB and the guest hung with no DMA, so a multi-chunk
    // update has to retire.
    cases++;
    stage_w[0] = 32'h0; stage_w[1] = 0;
    stage_w[2] = 32'd4080; stage_w[3] = 0;
    for (int i = 0; i < 1020; i++)
      stage_w[4 + i] = 32'(i) ^ 32'hA5A5_0000;
    stage(4 + 1020, pb);
    poison(DSTB, BUFZ);
    for (int i = 0; i < 4080; i++)
      ewr8(DSTB + i, 8'(((32'(i >> 2) ^ 32'hA5A5_0000) >> (8 * (i & 3)))));
    issue('{op: APU_XFER_OP_UPDATE, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, '0, pl);
    check(pl.code == APU_SH_DONE_OK, "update 4k done code");
    cmp_range(DSTB, DSTB + BUFZ, "update 4k");
    axi_balance("update 4k");

    // dataSize % 4 != 0 -> FAULT
    cases++;
    stage_w[0] = 32'h0; stage_w[1] = 0;
    stage_w[2] = 32'd62; stage_w[3] = 0;
    stage(4, pb);
    poison(DSTB, BUFZ);
    wmark = w_n;
    issue('{op: APU_XFER_OP_UPDATE, pay_base: 32'(pb),
           regions: '0, src_base: '0, src_size: '0,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, '0, pl);
    check(pl.code == APU_SH_DONE_FAULT, "update misaligned FAULT");
    check(w_n == wmark, "update misaligned: zero W beats");

    // ============ negative: region past dst mapping ======================
    cases++;
    stage_w[0] = 0; stage_w[1] = 0;               // srcOff = 0
    stage_w[2] = 32'h1000; stage_w[3] = 0;        // dstOff = 4096
    stage_w[4] = 32'h1400; stage_w[5] = 0;        // size = 5120 > rem
    stage(6, pb);
    fill_src(SRCB, BUFZ, 900);
    poison(DSTB, BUFZ);
    wmark = w_n;
    issue('{op: APU_XFER_OP_COPY, pay_base: 32'(pb),
           regions: 16'd1, src_base: SRCB, src_size: BUFZ,
           dst_base: DSTB, dst_size: BUFZ, img0: '0, img1: '0}, '0, pl);
    check(pl.code == APU_SH_DONE_FAULT, "oob copy FAULT");
    check(w_n == wmark, "oob copy: zero W beats");
    cmp_range(DSTB, DSTB + BUFZ, "oob dst untouched");

    // ============ negative: overlapping src/dst ==========================
    cases++;
    stage_w[0] = 32'h0;    stage_w[1] = 0;        // src = [0,256)
    stage_w[2] = 32'h80;   stage_w[3] = 0;        // dst = [128,384)
    stage_w[4] = 32'h100;  stage_w[5] = 0;
    stage(6, pb);
    fill_src(SRCB, BUFZ, 901);
    wmark = w_n;
    issue('{op: APU_XFER_OP_COPY, pay_base: 32'(pb),
           regions: 16'd1, src_base: SRCB, src_size: BUFZ,
           dst_base: SRCB, dst_size: BUFZ, img0: '0, img1: '0}, '0, pl);
    check(pl.code == APU_SH_DONE_FAULT, "overlap copy FAULT");
    check(w_n == wmark, "overlap copy: zero W beats");
    cmp_range(SRCB, SRCB + BUFZ, "overlap buffer untouched");

    // ============ image ops: B2I / I2B round-trip ==========================
    // geometry IM0: w=12 h=8 mips=2 layers=2 fmt=2 (RGBA8_UNORM bpp=4)
    //   pitch0 = align(48,64) = 64, mip_bytes0 = 512, mip_off1 = 512
    //   pitch1 = 64 (w_m=6 -> align(24,64)), mip_bytes1 = 256
    //   layer_bytes = 768, size = 1536
    begin
      automatic apu_xfer_img_t im;
      automatic logic [31:0] rg [];
      im = '{base: IMGB, size: 1536, w: 16'd12, h: 16'd8, fmt: 8'd2,
             mips: 5'd2, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd768};
      // B2I: one region per mip covering both layers, packed rows
      // region {bo u64, rl, ih, asp, mip, bl, lc, x, y, z, w, h, d}
      rg = new[28];
      // mip0: packed 12x8 rows x2 layers = 768 B at bo=0
      rg[0]=0; rg[1]=0; rg[2]=0; rg[3]=0; rg[4]=1; rg[5]=0;
      rg[6]=0; rg[7]=2; rg[8]=0; rg[9]=0; rg[10]=0;
      rg[11]=12; rg[12]=8; rg[13]=1;
      // mip1: 6x4 x2 layers = 192 B at bo=768
      rg[14]=768; rg[15]=0; rg[16]=0; rg[17]=0; rg[18]=1; rg[19]=1;
      rg[20]=0; rg[21]=2; rg[22]=0; rg[23]=0; rg[24]=0;
      rg[25]=6; rg[26]=4; rg[27]=1;
      cases++;
      poison(IMGB, 1536);
      fill_src(SRCB, 960, 42);
      // shadow: image gets layer-major packed rows inside pitch-64 rows
      for (int l = 0; l < 2; l++)
        for (int y = 0; y < 8; y++)
          for (int i = 0; i < 48; i++)
            ewr8(IMGB + l*768 + y*64 + i,
                 erd8(SRCB + l*384 + y*48 + i));
      for (int l = 0; l < 2; l++)
        for (int y = 0; y < 4; y++)
          for (int i = 0; i < 24; i++)
            ewr8(IMGB + l*768 + 512 + y*64 + i,
                 erd8(SRCB + 768 + l*96 + y*24 + i));
      run_b2i(im, SRCB, 960, 2, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "b2i done code");
      cmp_range(IMGB, IMGB + 1536, "b2i image");
      axi_balance("b2i");

      // I2B back to dst buffer (packed layout == src layout)
      cases++;
      rg[0]=0; rg[14]=768;
      poison(DSTB, 960);
      for (int i = 0; i < 960; i++)
        ewr8(DSTB + i, erd8(SRCB + i));
      run_i2b(im, DSTB, 960, 2, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "i2b done code");
      cmp_range(DSTB, DSTB + 960, "i2b buffer");
      axi_balance("i2b");
    end

    // ============ I2I / BLIT image->image ================================
    // IS8: src 8x8 RGBA8 mips1 lay1 (pitch64 -> layer_bytes 512)
    // ID8: dst 8x8 same geometry at IMGB+0x1000
    // ID16: dst 16x16 at IMGB+0x2000 (pitch64 -> layer_bytes 1024)
    begin
      automatic apu_xfer_img_t is8, id8, id16, is5, id10;
      automatic logic [31:0] rg [];
      is8  = '{base: IMGB,         size: 512,  w: 8,  h: 8,  fmt: 8'd2,
               mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd512};
      id8  = '{base: IMGB + 32'h1000, size: 512,  w: 8,  h: 8,  fmt: 8'd2,
               mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd512};
      id16 = '{base: IMGB + 32'h2000, size: 1024, w: 16, h: 16, fmt: 8'd2,
               mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
      // odd-width pair for the 2x path's 4-byte tail fragment: src 5x4
      // (pitch64, 20 B used/row -> 8,8,4 B read beats) -> dst 10x8
      is5  = '{base: IMGB + 32'h3000, size: 256, w: 5,  h: 4,  fmt: 8'd2,
               mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd256};
      id10 = '{base: IMGB + 32'h4000, size: 512, w: 10, h: 8,  fmt: 8'd2,
               mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd512};

      // ---- I2I full 8x8 copy -------------------------------------------
      cases++;
      rg = new[17];
      rg[0]=1; rg[1]=0; rg[2]=0; rg[3]=1;          // srcSub asp/mip/base/lay
      rg[4]=0; rg[5]=0; rg[6]=0;                  // srcOff 0,0,0
      rg[7]=1; rg[8]=0; rg[9]=0; rg[10]=1;         // dstSub
      rg[11]=0; rg[12]=0; rg[13]=0;               // dstOff 0,0,0
      rg[14]=8; rg[15]=8; rg[16]=1;               // extent 8,8,1
      poison(is8.base, 512); poison(id8.base, 512);
      fill_img(is8, 7);
      run_i2i(is8, id8, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "i2i done code");
      m_apply_i2i(is8, id8, 1, rg);
      cmp_range(id8.base, id8.base + 512, "i2i dst");
      cmp_range(is8.base, is8.base + 512, "i2i src");
      axi_balance("i2i");

      // ---- I2I sub-rect 4x4 src(1,1)->dst(2,2) --------------------------
      cases++;
      rg[4]=1; rg[5]=1;                            // srcOff 1,1,0
      rg[11]=2; rg[12]=2;                          // dstOff 2,2,0
      rg[14]=4; rg[15]=4;                          // extent 4,4,1
      poison(id8.base, 512);
      fill_img(is8, 11);
      // dst outside the 4x4 window stays poison: reset shadow to poison
      // for the whole dst then apply only the window (m_apply handles it)
      for (int i = 0; i < 512; i++) ewr8(id8.base + i, 8'hA5);
      run_i2i(is8, id8, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "i2i sub done code");
      m_apply_i2i(is8, id8, 1, rg);
      cmp_range(id8.base, id8.base + 512, "i2i sub dst");
      axi_balance("i2i_sub");

      // ---- BLIT unscaled 8x8->8x8 (XBlitCvt -> I2I) ----------------------
      cases++;
      rg = new[20];
      rg[0]=1; rg[1]=0; rg[2]=0; rg[3]=1;          // srcSub
      rg[4]=0; rg[5]=0; rg[6]=0;                  // srcOff0 0,0,0
      rg[7]=8; rg[8]=8; rg[9]=1;                  // srcOff1 8,8,1
      rg[10]=1; rg[11]=0; rg[12]=0; rg[13]=1;      // dstSub
      rg[14]=0; rg[15]=0; rg[16]=0;               // dstOff0 0,0,0
      rg[17]=8; rg[18]=8; rg[19]=1;               // dstOff1 8,8,1
      poison(id8.base, 512);
      fill_img(is8, 23);
      for (int i = 0; i < 512; i++) ewr8(id8.base + i, 8'hA5);
      run_blit(is8, id8, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "blit unscaled done code");
      m_apply_blit(is8, id8, 1, rg);
      cmp_range(id8.base, id8.base + 512, "blit unscaled dst");
      axi_balance("blit_unscaled");

      // ---- BLIT scaled 8x8->16x16 NEAREST (dedicated 2x path) ---------
      // exact-2x, bpp==4, zero offsets, mip0/layer0: each src texel -> a
      // {texel,texel} dst frag, each src row emitted on two dst rows.
      cases++;
      rg[17]=16; rg[18]=16;                       // dstOff1 16,16,1 (2x)
      poison(id16.base, 1024);
      fill_img(is8, 31);
      for (int i = 0; i < 1024; i++) ewr8(id16.base + i, 8'hA5);
      run_blit(is8, id16, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "blit scaled done code");
      m_apply_blit(is8, id16, 1, rg);
      cmp_range(id16.base, id16.base + 1024, "blit scaled dst");
      cmp_range(is8.base, is8.base + 512, "blit scaled src");
      axi_balance("blit_scaled");

      // ---- BLIT scaled 5x4->10x8 NEAREST: odd width -> 4B tail frag ----
      cases++;
      rg = new[20];
      rg[0]=1; rg[1]=0; rg[2]=0; rg[3]=1;          // srcSub
      rg[4]=0; rg[5]=0; rg[6]=0;                  // srcOff0 0,0,0
      rg[7]=5; rg[8]=4; rg[9]=1;                  // srcOff1 5,4,1
      rg[10]=1; rg[11]=0; rg[12]=0; rg[13]=1;      // dstSub
      rg[14]=0; rg[15]=0; rg[16]=0;               // dstOff0 0,0,0
      rg[17]=10; rg[18]=8; rg[19]=1;              // dstOff1 10,8,1 (2x)
      poison(is5.base, 256); poison(id10.base, 512);
      fill_img(is5, 41);
      run_blit(is5, id10, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "blit scaled odd done code");
      m_apply_blit(is5, id10, 1, rg);
      cmp_range(id10.base, id10.base + 512, "blit scaled odd dst");
      cmp_range(is5.base, is5.base + 256, "blit scaled odd src");
      axi_balance("blit_scaled_odd");

      // ---- BLIT 8x8->12x12 (non-2x): still refused, no write -----------
      cases++;
      rg[17]=12; rg[18]=12;                       // dstOff1 12,12,1
      poison(id16.base, 1024);
      for (int i = 0; i < 1024; i++) ewr8(id16.base + i, 8'hA5);
      run_blit(is8, id16, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT,
            "blit non2x FAULT (gate holds)");
      cmp_range(id16.base, id16.base + 1024, "blit non2x dst untouched");
      axi_balance("blit_non2x");
    end

    // ============ CLEAR: five format classes ===============================
    // IM1: w=16 h=16 mips=3 layers=2 fmt=2 RGBA8_UNORM
    //   mip_bytes = 1024, 512, 256 -> layer_bytes 1792, size 3584
    begin
      automatic apu_xfer_img_t im;
      automatic logic [31:0] cw [4];
      automatic logic [31:0] rg [];
      automatic int unsigned fp;
      im = '{base: IMGB, size: 3584, w: 16'd16, h: 16'd16, fmt: 8'd2,
             mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1792};
      fp = 3584;
      cases++;
      poison(IMGB, fp);
      fill_src(IMGB, fp, 77);
      cw[0]=32'h3F00_0000; cw[1]=32'h3E80_0000;  // 0.5, 0.25
      cw[2]=32'h3F40_0000; cw[3]=32'h3F80_0000;  // 0.75, 1.0
      rg = new[5]; rg[0]=1; rg[1]=1; rg[2]=2; rg[3]=1; rg[4]=1;
      m_apply_clear(im, cw, 1, rg);
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "clear rgba8 done code");
      cmp_range(IMGB, IMGB + fp, "clear rgba8 (subrange only)");
      axi_balance("clear rgba8");

      // fmt=3 R8G8B8A8_SRGB: colour comps through the LUT, alpha UNORM
      cases++;
      im.fmt = 8'd3;
      poison(IMGB, fp); fill_src(IMGB, fp, 78);
      rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=2;
      m_apply_clear(im, cw, 1, rg);
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "clear srgb done code");
      cmp_range(IMGB, IMGB + fp, "clear srgb");
      axi_balance("clear srgb");

      // fmt=6 R16G16B16A16_SFLOAT bpp=8: layer_bytes doubles
      // pitch0 = align(128,64) = 128, mb = 2048,1024,512 -> lb 3584
      begin
        automatic apu_xfer_img_t im2;
        im2 = '{base: IMGB, size: 7168, w: 16'd16, h: 16'd16, fmt: 8'd6,
                mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd3584};
        cases++;
        fp = 7168;
        poison(IMGB, fp); fill_src(IMGB, fp, 79);
        // denormal-ish f32 2^-30 and 70000 (>65504 -> fp16 inf)
        cw[0]=32'h3100_0000; cw[1]=32'h4788_AC80;  // ~2^-30, 70000
        cw[2]=32'h3F00_0000; cw[3]=32'h3F80_0000;  // 0.5, 1.0
        rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=3; rg[3]=0; rg[4]=1;
        m_apply_clear(im2, cw, 1, rg);
        run_clear(im2, cw, 1, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "clear rgba16f done code");
        cmp_range(IMGB, IMGB + fp, "clear rgba16f");
        axi_balance("clear rgba16f");
      end

      // fmt=7 R32_SFLOAT bpp=4 ncomp=1: raw fp32 word
      // pitch0 = align(64,64) = 64; reuse IM1 geometry, mips=1 layer=1
      begin
        automatic apu_xfer_img_t im3;
        im3 = '{base: IMGB, size: 1024, w: 16'd16, h: 16'd16, fmt: 8'd7,
                mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
        cases++;
        fp = 1024;
        poison(IMGB, fp); fill_src(IMGB, fp, 80);
        cw[0]=32'h4049_0FDB; cw[1]=0; cw[2]=0; cw[3]=0;  // pi f32
        rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        m_apply_clear(im3, cw, 1, rg);
        run_clear(im3, cw, 1, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "clear r32f done code");
        cmp_range(IMGB, IMGB + fp, "clear r32f");
        axi_balance("clear r32f");
      end

      // fmt=10 R32_UINT bpp=4 ncomp=1: raw uint32 union word
      begin
        automatic apu_xfer_img_t im4;
        im4 = '{base: IMGB, size: 1024, w: 16'd16, h: 16'd16, fmt: 8'd10,
                mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
        cases++;
        fp = 1024;
        poison(IMGB, fp); fill_src(IMGB, fp, 81);
        cw[0]=32'hFFFF_FFFF; cw[1]=0; cw[2]=0; cw[3]=0;
        rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        m_apply_clear(im4, cw, 1, rg);
        run_clear(im4, cw, 1, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "clear r32u done code");
        cmp_range(IMGB, IMGB + fp, "clear r32u");
        axi_balance("clear r32u");
      end

      // fmt=15 R8G8B8A8_UINT bpp=4 ncomp=4 cb=8: integer clear words
      // truncate to the 8-bit component — values above 0xFF would spill
      // into the neighbouring components without the mask
      begin
        automatic apu_xfer_img_t im5;
        im5 = '{base: IMGB, size: 1024, w: 16'd16, h: 16'd16, fmt: 8'd15,
                mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
        cases++;
        fp = 1024;
        poison(IMGB, fp); fill_src(IMGB, fp, 83);
        cw[0]=32'h0000_01FF; cw[1]=32'h0000_02AB;
        cw[2]=32'h0000_03CD; cw[3]=32'h0000_04EF;
        rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        m_apply_clear(im5, cw, 1, rg);
        run_clear(im5, cw, 1, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "clear rgba8u done code");
        cmp_range(IMGB, IMGB + fp, "clear rgba8u");
        axi_balance("clear rgba8u");
        // literal read through the aperture (not the mirrored model):
        // each texel stores FF AB CD EF -> LE word 32'hEFCDABFF
        check(rd8(AB + 64'(IMGB))         == 8'hFF &&
              rd8(AB + 64'(IMGB + 1))     == 8'hAB &&
              rd8(AB + 64'(IMGB + 2))     == 8'hCD &&
              rd8(AB + 64'(IMGB + 3))     == 8'hEF,
              "clear rgba8u texel(0,0) = FF AB CD EF");
        check(rd8(AB + 64'(IMGB + 1020))  == 8'hFF &&
              rd8(AB + 64'(IMGB + 1021))  == 8'hAB &&
              rd8(AB + 64'(IMGB + 1022))  == 8'hCD &&
              rd8(AB + 64'(IMGB + 1023))  == 8'hEF,
              "clear rgba8u texel(15,15) = FF AB CD EF");
      end

      // ---- negatives: every CLEAR range rule faults before a write ----
      // (a) aspect != COLOR
      cases++;
      im = '{base: IMGB, size: 3584, w: 16'd16, h: 16'd16, fmt: 8'd2,
             mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1792};
      fp = 3584;
      poison(IMGB, fp); fill_src(IMGB, fp, 82);
      rg = new[5]; rg[0]=4; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "clear aspect FAULT");
      check(w_n == wmark, "clear aspect: zero W beats");
      cmp_range(IMGB, IMGB + fp, "clear aspect untouched");
      // (b) baseMip + levelCount > mips
      cases++;
      rg = new[5]; rg[0]=1; rg[1]=2; rg[2]=2; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "clear mip-oob FAULT");
      check(w_n == wmark, "clear mip-oob: zero W beats");
      cmp_range(IMGB, IMGB + fp, "clear mip-oob untouched");
      // (c) baseLayer + layerCount > layers
      cases++;
      rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=1; rg[4]=2;
      wmark = w_n;
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "clear layer-oob FAULT");
      check(w_n == wmark, "clear layer-oob: zero W beats");
      cmp_range(IMGB, IMGB + fp, "clear layer-oob untouched");
      // (d) levelCount == 0
      cases++;
      rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=0; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_clear(im, cw, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "clear lc0 FAULT");
      check(w_n == wmark, "clear lc0: zero W beats");
    end

    // ============ CLEAR depth: D32_SFLOAT / D16_UNORM ====================
    // vkCmdClearDepthStencilImage (stage A): the CLEARI descriptor
    // carries depth in src_base, stencil in src_size and flags the
    // record with dst_size[0]; the payload is only the 5-word ranges
    // (aspect must be DEPTH=2).  D32 stores the fp32 bits raw, D16 the
    // UNORM16 conversion; D24S8 (fmt 14) is refused for CLEARI.
    begin
      automatic apu_xfer_img_t im;
      automatic logic [31:0] rg [];
      automatic int unsigned fp;

      // D1: D32_SFLOAT, depth 0.75 raw; one range over mips 1-2 of
      // layer 1 of a two-layer image
      im = '{base: IMGB, size: 3584, w: 16'd16, h: 16'd16, fmt: 8'd12,
             mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1792};
      fp = 3584;
      cases++;
      poison(IMGB, fp); fill_src(IMGB, fp, 83);
      rg = new[5]; rg[0]=2; rg[1]=1; rg[2]=2; rg[3]=1; rg[4]=1;
      m_apply_dclear(im, 32'h3F40_0000, 1, rg);
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "dclear d32 done code");
      cmp_range(IMGB, IMGB + fp, "dclear d32 (subrange only)");
      axi_balance("dclear d32");

      // D2: D16_UNORM, depth 0.3 -> UNORM16 0x4CCD; literal byte reads
      // on the corner texels bypass the mirrored model
      begin
        automatic apu_xfer_img_t im2;
        im2 = '{base: IMGB, size: 1024, w: 16'd16, h: 16'd16, fmt: 8'd13,
                mips: 5'd1, layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
        cases++;
        fp = 1024;
        poison(IMGB, fp); fill_src(IMGB, fp, 84);
        rg = new[5]; rg[0]=2; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        m_apply_dclear(im2, 32'h3E99_999A, 1, rg);
        run_dclear(im2, 32'h3E99_999A, 32'h5A, 1, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "dclear d16 done code");
        cmp_range(IMGB, IMGB + fp, "dclear d16");
        axi_balance("dclear d16");
        // texel (0,0) at offset 0 and texel (15,15) at 15*64+15*2=990;
        // rd8 reads the aperture, i.e. what the DUT wrote
        check(rd8(AB + 64'(IMGB))       == 8'hCD &&
              rd8(AB + 64'(IMGB + 1))   == 8'h4C,
              "dclear d16 texel(0,0) = CD 4C");
        check(rd8(AB + 64'(IMGB + 990))   == 8'hCD &&
              rd8(AB + 64'(IMGB + 991))   == 8'h4C,
              "dclear d16 texel(15,15) = CD 4C");
      end

      // D3: D16 at depth 1.0 -> 0xFFFF; two ranges in one record cover
      // both layers of a two-layer image
      begin
        automatic apu_xfer_img_t im3;
        im3 = '{base: IMGB, size: 2048, w: 16'd16, h: 16'd16, fmt: 8'd13,
                mips: 5'd1, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1024};
        cases++;
        fp = 2048;
        poison(IMGB, fp); fill_src(IMGB, fp, 85);
        rg = new[10];
        rg[0]=2; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        rg[5]=2; rg[6]=0; rg[7]=1; rg[8]=1; rg[9]=1;
        m_apply_dclear(im3, 32'h3F80_0000, 2, rg);
        run_dclear(im3, 32'h3F80_0000, 32'h5A, 2, rg, pl);
        check(pl.code == APU_SH_DONE_OK, "dclear d16 2lay done code");
        cmp_range(IMGB, IMGB + fp, "dclear d16 2lay");
        axi_balance("dclear d16 2lay");
      end

      // ---- negatives: flag/format/aspect faults write nothing --------
      // N1: depth flag on a colour image (fmt 2)
      im = '{base: IMGB, size: 3584, w: 16'd16, h: 16'd16, fmt: 8'd2,
             mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1792};
      fp = 3584;
      cases++;
      poison(IMGB, fp); fill_src(IMGB, fp, 86);
      rg = new[5]; rg[0]=2; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "dclear on colour fmt FAULT");
      check(w_n == wmark, "dclear colour fmt: zero W beats");
      cmp_range(IMGB, IMGB + fp, "dclear colour fmt untouched");

      // N2: colour clear (flag clear) aimed at a D32 image
      im = '{base: IMGB, size: 3584, w: 16'd16, h: 16'd16, fmt: 8'd12,
             mips: 5'd3, layers: 10'd2, itype: 2'd1, samples: 2'd0, layer_bytes: 32'd1792};
      cases++;
      poison(IMGB, fp); fill_src(IMGB, fp, 87);
      begin
        automatic logic [31:0] cw [4];
        cw[0]=32'h3F40_0000; cw[1]=0; cw[2]=0; cw[3]=0;
        rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
        wmark = w_n;
        run_clear(im, cw, 1, rg, pl);
        check(pl.code == APU_SH_DONE_FAULT, "colour clr on depth FAULT");
        check(w_n == wmark, "colour clr on depth: zero W beats");
        cmp_range(IMGB, IMGB + fp, "colour clr on depth untouched");
      end

      // N3: depth clear, aspect COLOR (1)
      cases++;
      rg = new[5]; rg[0]=1; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "dclear aspect color FAULT");
      check(w_n == wmark, "dclear aspect color: zero W beats");
      cmp_range(IMGB, IMGB + fp, "dclear aspect color untouched");

      // N4: depth clear, aspect STENCIL (4)
      cases++;
      rg = new[5]; rg[0]=4; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "dclear aspect stencil FAULT");
      check(w_n == wmark, "dclear aspect stencil: zero W beats");
      cmp_range(IMGB, IMGB + fp, "dclear aspect stencil untouched");

      // N4b: depth clear, aspect DEPTH|STENCIL (6)
      cases++;
      rg = new[5]; rg[0]=6; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "dclear aspect d|s FAULT");
      check(w_n == wmark, "dclear aspect d|s: zero W beats");
      cmp_range(IMGB, IMGB + fp, "dclear aspect d|s untouched");

      // N5: depth flag on fmt 14 (D24S8, D32 geometry, bpp 4)
      im.fmt = 8'd14;
      cases++;
      rg = new[5]; rg[0]=2; rg[1]=0; rg[2]=1; rg[3]=0; rg[4]=1;
      wmark = w_n;
      run_dclear(im, 32'h3F40_0000, 32'h5A, 1, rg, pl);
      check(pl.code == APU_SH_DONE_FAULT, "dclear fmt14 FAULT");
      check(w_n == wmark, "dclear fmt14: zero W beats");
      cmp_range(IMGB, IMGB + fp, "dclear fmt14 untouched");
    end

    // ============ 1D r32_uint, height 1, VK_REMAINING_MIP_LEVELS =======
    // CTS clear_color_image.1d uses a 256-wide chain and a second
    // range whose levelCount is ~0.  An unclamped count never reaches
    // XDone (the mip cursor is 4 bits).
    begin
      automatic apu_xfer_img_t im1;
      automatic logic [31:0] cw [4];
      automatic logic [31:0] rg [];
      automatic logic [31:0] rge [];
      // pitches 1024+512+256+128+64*5 = 2240
      im1 = '{base: IMGB, size: 2240, w: 16'd256, h: 16'd1, fmt: 8'd10,
              mips: 5'd9, layers: 10'd1, itype: 2'd0,
              samples: 2'd0, layer_bytes: 32'd2240};
      cases++;
      poison(IMGB, 2240);
      fill_src(IMGB, 2240, 90);
      cw[0]=32'hA5A5_A5A5; cw[1]=0; cw[2]=0; cw[3]=0;
      rg = new[5];
      rg[0]=1; rg[1]=4; rg[2]=32'hFFFF_FFFF; rg[3]=0; rg[4]=1;
      rge = new[5];
      rge[0]=1; rge[1]=4; rge[2]=5; rge[3]=0; rge[4]=1;
      m_apply_clear(im1, cw, 1, rge);
      cycles_mark = cycles;
      run_clear(im1, cw, 1, rg, pl);
      $display("CLEAR1D cycles=%0d", cycles - cycles_mark);
      check(cycles - cycles_mark < 20000, "clear 1d remaining bounded");
      check(pl.code == APU_SH_DONE_OK, "clear 1d remaining done code");
      cmp_range(IMGB, IMGB + 2240, "clear 1d remaining");
      axi_balance("clear 1d remaining");

      // height-1 buffer->image of mip 0 (256 texels) and mip 8 (1 texel)
      cases++;
      rg = new[28];
      rg[0]=0; rg[1]=0; rg[2]=0; rg[3]=0; rg[4]=1; rg[5]=0;
      rg[6]=0; rg[7]=1; rg[8]=0; rg[9]=0; rg[10]=0;
      rg[11]=256; rg[12]=1; rg[13]=1;
      rg[14]=0; rg[15]=0; rg[16]=0; rg[17]=0; rg[18]=1; rg[19]=8;
      rg[20]=0; rg[21]=1; rg[22]=0; rg[23]=0; rg[24]=0;
      rg[25]=1; rg[26]=1; rg[27]=1;
      poison(IMGB, 2240);
      fill_src(SRCB, 1024, 91);
      for (int i = 0; i < 1024; i++)
        ewr8(IMGB + i, erd8(SRCB + i));
      // mip 8 sits at offset 2240-64 = 2176; one texel, pitch 64
      for (int i = 0; i < 4; i++)
        ewr8(IMGB + 2176 + i, erd8(SRCB + i));
      run_b2i(im1, SRCB, 1024, 2, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "b2i 1d done code");
      cmp_range(IMGB, IMGB + 2240, "b2i 1d image");
      axi_balance("b2i 1d");
    end

    // ============ 3D 32x29x3 R32_UINT, full mip chain =================
    // Same shape as clear_color_image.3d.*_32x29x3: six mips, a
    // {base 0, count 1} clear of the whole depth, then one
    // copy-image-to-buffer region per mip with layerCount 1 and
    // extent.depth = that mip's depth.  The buffer is tightly packed.
    begin
      automatic apu_xfer_img_t im3;
      automatic logic [31:0] cw [4];
      automatic logic [31:0] rg [];
      automatic logic [31:0] rge [];
      automatic int unsigned lb, boff, bsz, wm, hm, dm;
      im3 = '{base: IMGB, size: 0, w: 16'd32, h: 16'd29, fmt: 8'd10,
              mips: 5'd6, layers: 10'd3, itype: 2'd2, samples: 2'd0, layer_bytes: 0};
      lb = m_mip_off(im3, 6);
      im3.layer_bytes = lb;
      im3.size = lb * 3;
      cases++;
      // Poison is not the clear byte.  A no-op clear must not compare
      // equal to the expected image.
      for (int i = 0; i < int'(im3.size); i++) begin
        wr8(AB + IMGB + i, 8'h5A);
        ewr8(IMGB + i, 8'h5A);
      end
      cw[0] = 32'hA5A5_A5A5; cw[1] = 0; cw[2] = 0; cw[3] = 0;
      // threshold mip is 6/2 = 3; the second range is the rest
      rg  = new[10];
      rge = new[10];
      rg[0] = 1; rg[1] = 0; rg[2] = 3; rg[3] = 0; rg[4] = 1;
      rg[5] = 1; rg[6] = 3; rg[7] = 3; rg[8] = 0; rg[9] = 1;
      rge[0] = 1; rge[1] = 0; rge[2] = 3; rge[3] = 0; rge[4] = 3;
      rge[5] = 1; rge[6] = 3; rge[7] = 3; rge[8] = 0; rge[9] = 3;
      m_apply_clear(im3, cw, 2, rge);
      run_clear(im3, cw, 2, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "clear 3d chain done code");
      cmp_range(IMGB, IMGB + im3.size, "clear 3d chain image");
      axi_balance("clear 3d chain");

      cases++;
      rg = new[6 * 14];
      boff = 0;
      for (int m = 0; m < 6; m++) begin
        wm = (32 >> m) == 0 ? 1 : (32 >> m);
        hm = (29 >> m) == 0 ? 1 : (29 >> m);
        dm = (3 >> m) == 0 ? 1 : (3 >> m);
        rg[14*m+0] = boff; rg[14*m+1] = 0;
        rg[14*m+2] = 0; rg[14*m+3] = 0;
        rg[14*m+4] = 1; rg[14*m+5] = m;
        rg[14*m+6] = 0; rg[14*m+7] = 1;
        rg[14*m+8] = 0; rg[14*m+9] = 0; rg[14*m+10] = 0;
        rg[14*m+11] = wm; rg[14*m+12] = hm; rg[14*m+13] = dm;
        boff += wm * hm * dm * 4;
      end
      bsz = boff;
      for (int i = 0; i < int'(bsz); i++) begin
        wr8(AB + SRCB + i, 8'h5A);
        ewr8(SRCB + i, 8'h5A);
      end
      boff = 0;
      for (int m = 0; m < 6; m++) begin
        wm = (32 >> m) == 0 ? 1 : (32 >> m);
        hm = (29 >> m) == 0 ? 1 : (29 >> m);
        dm = (3 >> m) == 0 ? 1 : (3 >> m);
        for (int z = 0; z < dm; z++)
          for (int y = 0; y < hm; y++)
            for (int x = 0; x < wm; x++)
              for (int b = 0; b < 4; b++)
                ewr8(SRCB + boff + ((z * hm + y) * wm + x) * 4 + b,
                     8'hA5);
        boff += wm * hm * dm * 4;
      end
      run_i2b(im3, SRCB, bsz, 6, rg, pl);
      check(pl.code == APU_SH_DONE_OK, "i2b 3d chain done code");
      cmp_range(SRCB, SRCB + bsz, "i2b 3d chain buffer");
      axi_balance("i2b 3d chain");
    end

    // ============ Enable=0 fixture ========================================
    check(!o_wr && !o_dn && !o_opv && !o_opr && !o_bsy &&
          o_areq == '0,
          "Enable=0 outputs quiet");

    // FP0 leg counters (aggregate across cases; PerfClassEn=1 arm)
    $display("PERF xfer busy=%0d rd=%0d wr=%0d setup=%0d",
             i_dut.gen_on.gen_leg.busy_q,
             i_dut.gen_on.gen_leg.leg_q[0],
             i_dut.gen_on.gen_leg.leg_q[1],
             i_dut.gen_on.gen_leg.leg_q[2]);
    $display("TB_XFER done: cases=%0d checks=%0d errors=%0d cycles=%0d",
             cases, checks, errors, cycles);
    if (errors == 0)
      $display("PASS tb_g6lc_apu_xfer cases=%0d checks=%0d cycles=%0d",
               cases, checks, cycles);
    else             $display("FAIL");
    $finish;
  end
endmodule
