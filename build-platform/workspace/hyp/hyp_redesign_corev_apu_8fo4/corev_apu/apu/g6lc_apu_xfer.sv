// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// §12.3 phase C / increment 5a of architecture/uncore/apu-vulkan-engine.md:
// the Xfer engine — hardware execution of vkCmdCopyBuffer, vkCmdFillBuffer
// and vkCmdUpdateBuffer as bulk DMA over the shared AXI master.
//
// cmdexec resolves the operand buffers into an apu_xfer_desc_t sideband
// (aperture-relative {base, size} per operand) and hands the work record
// here; the U64 operands (copy regions, dstOffset/size, update data) ride
// the cmdrec payload arena and are replayed through PAYREAD (a third
// cmdrec requester — vgtop arbitration is pump > cmdexec > xfer).
//
// Datapath: every operand goes through the existing checked pair
// g6lc_apu_dma_read / g6lc_apu_dma_write.  The pair speaks the same
// right-justified fragment format ({data, contiguous-low keep,
// chunk-relative offset, last}), so COPY is a fragment FIFO from reader
// to writer — the write engine's own stepping performs the src/dst
// realignment (Vulkan imposes no alignment on copy offsets).  FILL and
// UPDATE bypass the reader and feed the FIFO directly (UPDATE reads its
// data words back through PAYREAD).  All region/offset bounds and the
// Vulkan no-overlap rule are validated in pass A before any write
// request is issued in pass B, so a refused record writes zero bytes.
// Requests are chunked to Dma{Read,Write}MaxBytes.
//
// The read engine emits checked bursts (page-split at 4 KiB, up to
// DmaReadBurstBeats beats); the write engine performs one narrow AXI
// write round trip per fragment step.  One read and one write are
// outstanding at a time — the next performance step is deeper
// outstanding (multi-request pipelining) in both engines.
//
// A DMA completion with status != APU_DMA_OK, or an engine bus_fault,
// completes the record APU_SH_DONE_FAULT (cmdexec marks the submit
// DEVICE_LOST) and poisons the engine until reset: later records fail
// fast instead of hanging on a halted DMA leg.  The engines themselves
// latch protocol faults in their Halted state until rst_ni.
//
// Config seam: apu_cfg_legal forbids Dma{Read,Write}En under VenusEn, so
// the pair sees a derived view — the Venus window/burst geometry with the
// internal DMA legs on and the guest-facing VIRGL surface cleared.  This
// is an internal engine only; the outer ApuCfg keeps the F1 split.
//
// flush_i (engine reset, from vgsys): cancels both legs, drains in-flight
// bursts to completion or halt, drops the work item without a done pulse,
// and returns to idle — an issued AXI transaction always retires before
// eng_rst_n falls.
//
// §12.3 C/5b-r2: all image-class address generation runs through ONE
// shared iterative 32x32->64 multiplier (MulRadixBits bits per cycle,
// default 8 -> 4 cycles per product).  Each image op compiles into a
// short micro-program — a list of {op, dst, a, b} steps walked one
// product/sum per XCalc cycle — so no parallel multiplier sits in any
// image state.  Image addressing is 32-bit aperture-relative: any
// product or sum that exceeds 32 bits, and any bufferOffset upper
// word != 0, is a validation fault (DEVICE_LOST) — the DMA mapping is
// a second line of defence, never the correctness check.  The CLEAR
// sRGB encode walks the 256-entry LUT one binary-search step per
// cycle (8 cycles per component), not an unrolled compare chain.
//
// vkCmdClearDepthStencilImage rides the same CLEARI op: the descriptor
// carries the value in fields CLEARI does not otherwise use —
// dst_size[0]=1 flags a depth-stencil clear, src_base holds the depth
// fp32 bits and src_size the stencil — and the payload holds only the
// 5-word aspect ranges (no colour words).  Stage A clears D32_SFLOAT
// and D16_UNORM; D24S8 and any flag/format mismatch fault before a
// single write.
//
// Timing impact: the widest state element is the fragment FIFO
// (FifoDepth x 105 bits, flops — a deeper geometry should move to
// tc_sram); control is a micro-FSM with one PAYREAD / AXI beat per
// micro-step.  The shared multiplier's per-cycle cone is one
// MulRadixBits x 32 partial-product plus a 64-bit accumulate.
//
// Review checklist: async active-low reset; always_ff/always_comb split;
// no latches; Enable=0 constant-inactive netlist; no new clocks.

module g6lc_apu_xfer
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_srgb_pkg::*;
#(
  parameter bit          Enable = 1'b0,
  // outer (Venus) view; the DMA pair gets apu_xfer_cfg(ApuCfg)
  parameter apu_cfg_t    ApuCfg = ApuVenus,
  // fragments between the read leg and the write leg; flops
  parameter int unsigned FifoDepth = 32,
  // §12.3 C/5b-r2: shared iterative-multiplier radix — one
  // MulRadixBits-bit digit of the multiplicand per cycle
  // (8 -> a 32x32 product completes in 4 cycles)
  parameter int unsigned MulRadixBits = 2,
  // FP0 frame counters: read/write leg + setup occupancy, read
  // hierarchically by benches (no port; 0 = no cells)
  parameter bit          PerfClassEn = 1'b0
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  // work port (routed from cmdexec by vgtop; xf_i valid with work_i)
  input  logic              work_valid_i,
  output logic              work_ready_o,
  input  apu_cmdexec_work_t work_i,
  input  apu_xfer_desc_t    xf_i,
  output logic              done_o,
  output apu_sh_done_t      done_pl_o,
  // §5a G3b-iii: record payloads are PayMem chunks — operand words
  // are read straight through ObjPay at the absolute xf_i.pay_base
  output logic              op_req_valid_o,
  input  logic              op_req_ready_i,
  output apu_objpay_req_t   op_req_o,
  input  logic              op_cpl_valid_i,
  output logic              op_cpl_ready_o,
  input  apu_objpay_cpl_t   op_cpl_i,
  // aperture base (mapping base = ap_base_i + operand offset)
  input  logic [63:0]       ap_base_i,
  // engine reset: cancel + drain DMA, drop work, return idle
  input  logic              flush_i,
  // non-idle FSM (vgsys reset sequencer waits for this too)
  output logic              busy_o,
  // AXI master: union of the read leg (AR/R) and write leg (AW/W/B)
  output apu_dma_axi_req_t  axi_req_o,
  input  apu_dma_axi_resp_t axi_rsp_i
);
  // ---- derived internal DMA configuration -----------------------------
  // VenusEn configs may not enable the host-facing DMA legs; the xfer
  // pair is internal, so it runs on the Venus geometry with the legs
  // on and the guest-facing VIRGL surface cleared.  Declared at module
  // scope — constant functions under a generate cannot drive localparams.
  function automatic apu_cfg_t apu_xfer_cfg(input apu_cfg_t c);
    apu_cfg_t d;
    d = c;
    d.VenusEn          = 1'b0;
    // The internal DMA legs own neither a shader engine nor a display.
    d.OrderedQuadsEn   = 1'b0;
    d.FeatureEdid      = 1'b0;
    d.NumScanouts      = unsigned'(0);
    d.FeatureVirgl     = 1'b0;
    d.NumCapsets       = unsigned'(0);
    d.DmaReadEn        = 1'b1;
    d.DmaWriteEn       = 1'b1;
    d.DmaReadMaxBytes  = unsigned'(1048576);
    d.DmaWriteMaxBytes = unsigned'(1048576);
    return d;
  endfunction
  localparam apu_cfg_t    XCfg = apu_xfer_cfg(ApuCfg);
  localparam int unsigned ChunkMax =
      XCfg.DmaReadMaxBytes < XCfg.DmaWriteMaxBytes
      ? XCfg.DmaReadMaxBytes : XCfg.DmaWriteMaxBytes;
  localparam logic [63:0] WHOLE = 64'hFFFF_FFFF_FFFF_FFFF;

  if (!Enable) begin : gen_off
    assign work_ready_o   = 1'b0;
    assign done_o         = 1'b0;
    assign done_pl_o      = '0;
    assign op_req_valid_o = 1'b0;
    assign op_req_o       = '0;
    assign op_cpl_ready_o = 1'b0;
    assign busy_o         = 1'b0;
    assign axi_req_o      = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | work_valid_i |
                    (|work_i) | (|xf_i) | op_req_ready_i |
                    op_cpl_valid_i | (|op_cpl_i) | (|ap_base_i) |
                    flush_i | (|axi_rsp_i);
  end else begin : gen_on

    `ifndef SYNTHESIS
    initial begin
      assert (apu_cfg_legal(XCfg))
        else $fatal(1, "APU xfer: derived DMA configuration illegal");
      assert (FifoDepth >= 2)
        else $fatal(1, "APU xfer: FifoDepth < 2");
      assert (MulRadixBits >= 1 && MulRadixBits <= 32 &&
              32 % MulRadixBits == 0)
        else $fatal(1, "APU xfer: MulRadixBits must divide 32");
    end
    `endif

    typedef enum logic [5:0] {
      XIdle, XStart,
      XPay,                          // u64 arena fetch (2 x PAYREAD)
      XHdrA, XHdrB, XHdrPrep, XHdrChk, // FILL/UPDATE {dstOffset, size}
      XVaS, XVaD, XVaChkP, XVaChk,   // pass A: 2-stage region bounds
      XOvA, XOvChkP0, XOvChkP, XOvChk, // pass A: overlap inner loop
      XExS, XExD, XExChk,            // pass B: region re-read
      XNextChunk,                    // 1-cycle chunk size saturation
      XReq,                          // issue one chunk's DMA requests
      XRun,                          // stream fragments
      XImgRd,                        // stream region words into rg_q
      XBlitCvt,                      // T1: VkImageBlit -> I2I region words
      XImgChk0, XImgChk,             // pass A: 2-stage region bounds
      XImgChkP, XImgChkN,            // pass A: 2-stage need <= operand size
      XCalc,                         // shared-multiplier micro-step
      XImgGo,                        // pass B: mip-loop for the region
      XImgMip,                       // mip_off[m] / pitch_m walk
      XImgMip2,                      // mip walk level advance
      XSeedR,                        // resume after the seed program
      XImgNxt, XImgNxt2,             // advance row/layer/region
      XClrPat,                       // build the packed clear pattern
      XSrEnc, XSrStep, XSrFin,       // sRGB binary search
      XClrMip,                       // clear: mip walk per range
      XSbRow,                        // scaled blit: arm one dst row
      XSbNxt,                        // scaled blit: advance row/layer
      // MSAA resolve averaging: reuse the I2I row/layer/region walk but
      // replace per-row streaming with a per-texel gather.  For each dst
      // texel, read the same texel from each of the N sample planes
      // (plane_bytes = layer_bytes>>samples apart), sum per byte into
      // res_acc, then write (sum + N/2) >> log2(N).  coff_q is the texel
      // byte cursor; res_plane_q is the per-sample read-only stride.
      XResRow,                       // begin a dst row's texel loop
      XResRd,                        // issue one sample-plane texel read
      XResRun,                       // stream read frags -> res_acc
      XResWr,                        // average + push/write the texel
      XResWrD,                       // wait write completion, next texel
      XDone, XAbort
    } xf_state_e;
    xf_state_e state_q, state_op_q;

    apu_xfer_desc_t xf_q;
    logic [31:0]    fill_q;            // FILL pattern (rec.imm[0])
    // PAYREAD u64 service: the caller presets pay_adr_q + pay_ret_q and
    // enters XPay; on return pw_q holds the pair
    logic           pay_fly_q, pay_fly_op_q, pay_half_q;
    logic [31:0]    pay_adr_q;
    xf_state_e      pay_ret_q;
    logic [63:0]    pw_q;
    // FILL/UPDATE operands
    logic [63:0]    hoff_q, hsz_q;
    // COPY state
    logic [15:0]    vi_q, vj_q, ei_q;
    logic [63:0]    so_q, do_q, sz_q;  // region under validation/execution
    logic [63:0]    os_q;              // probe region srcOffset
    // chunk/byte bookkeeping
    logic [63:0]    coff_q;            // region byte cursor
    logic [31:0]    csz_q;             // bytes in the in-flight chunk req
    logic [31:0]    csent_q;           // bytes pushed for this chunk
    logic [63:0]    rem_q;             // record bytes left to produce
    logic           rd_iss_q, wr_iss_q;  // request accepted
    logic           rd_done_q, wr_done_q; // completion consumed
    logic           xf_fault_q;
    logic           poison_q;          // a DMA leg faulted: fail fast
    // UPDATE producer
    logic           up_ph_q, up_ph_op_q, up_v_op_q, xf_fault_op_q;
    logic [31:0]    up_lo_q;
    logic           up_v_q;
    apu_dma_read_data_t up_frag_q;
    // ---- §12.3 C/5b: image-class record state -----------------------
    // region/range words staged whole: 14w (B2I/I2B), 17w (I2I),
    // 5w (CLEAR range, after the 4 colour words)
    // 18 region words for I2I/B2I; a VkImageBlit region stages 20 (T1)
    logic [31:0]    rg_q [20];
    // T1: the record arrived as BLIT (now running as I2I) — every region
    // re-read (pass B) goes back through XBlitCvt
    logic           blit_q;
    logic [4:0]     rw_i_q, rg_n_q;
    xf_state_e      rg_ret_q;
    logic [15:0]    ri_q;              // region index
    // mip walk: mip_off[m] accumulates pitch_i*h_i; captures at m
    logic [31:0]    im_acc_q, im_off_q, im_pitch_q;
    logic [15:0]    im_wm_q, im_hm_q;
    logic [4:0]     im_m_q, im_tgt_q;
    logic           im_dst_q;          // I2I: dst-image walk
    logic [31:0]    dm_off_q, dm_pitch_q;
    logic [15:0]    dm_wm_q, dm_hm_q;
    // row walk within a region
    logic [31:0]    r_lay_q, r_row_q;
    logic [31:0]    r_rows_q, r_lays_q;
    logic [3:0]     c_mip_q;           // CLEAR: mip cursor in the range
    logic [127:0]   clr_pat_q;         // packed texel repeated to 16 B
    logic [3:0]     clr_ci_q;          // pattern comp cursor
    logic [31:0]    clr_col_q [4];     // raw colour words
    logic           pass_b_q;          // 0 = validating sweep
    logic           chk_bad_q, chk_rlast_q, ov_hit_q, ov_jlast_q, ov_ilast_q;
    logic           va_bad_q;
    logic [63:0]    ov_s0_q, ov_d0_q, ov_d1_q, va_srem_q, va_drem_q;
    logic           seed_q;            // XImgNxt: seed row 0 vs advance
    // row addressing: so_q/do_q hold the current row base and step by
    // rstep per row, ladj = lstep-(rows-1)*rstep at a layer edge —
    // keeps the row loop multiply-free.  §5b-r2: image addressing is
    // 32-bit aperture-relative; the COPY path keeps u64 region words.
    logic [31:0]    s_rstep_q, s_ladj_q;
    logic [31:0]    d_rstep_q, d_ladj_q;
    logic [31:0]    r_sz_q;            // bytes per row (w*bpp)
    // ---- T1 scaled NEAREST blit (exact-2x, bpp==4, offsets 0, mip0/layer0)
    // A VkImageBlit whose dst extent is exactly 2x the src extent on both
    // axes runs a dedicated row-expansion path: each dst row re-reads src
    // row (yy>>1) and horizontally duplicates every texel into one
    // {texel,texel} fragment.  sblit_q gates every branch below so the
    // verified 1:1 ops are untouched.
    logic           sblit_q;           // scaled mode active this record
    logic [31:0]    sb_srclen_q;       // src row bytes  = extent.x*bpp
    logic [31:0]    sb_dstlen_q;       // dst row bytes  = 2*extent.x*bpp
    logic [31:0]    sb_last_off_q;     // precomputed sb_dstlen_q - 8 (0 CPA on push_frag.last!)
    logic [31:0]    sb_drows_q;        // dst rows this layer (=2*sey)
    logic [31:0]    sb_spit_q, sb_dpit_q;   // src/dst row pitch (bytes)
    logic [31:0]    sb_srow_q, sb_drow_q;   // current row byte addrs
    logic [31:0]    sb_yy_q;           // dst row index this layer
    apu_dma_read_data_t sb_frag_q;     // latched src fragment
    logic [1:0]     sb_ntex_q, sb_k_q; // texels in / next texel of frag
    logic           sb_have_q;         // a src frag is being expanded
    // ---- MSAA resolve averaging (res_q) --------------------------------
    // Gated on op==RESOLVE && img0.samples!=0 && bpp<=8.  Reuses the I2I
    // region/mip/row walk; the per-row stream is replaced by a per-texel
    // N-sample gather.  res_acc[i] sums byte i of the current texel over
    // all N sample planes (each <= N*255, fits 16 bits for N<=4).
    logic           res_q;             // resolve-averaging mode this record
    logic [1:0]     res_s_q;           // current sample index (0..N-1)
    logic [63:0]    res_plane_q;       // res_s_q * plane_bytes (read-only add)
    logic [15:0]    res_acc [0:7];     // per-byte sums, bpp <= 8 texels
    logic           res_wrp_q;         // averaged frag already pushed
    // ---- MSAA clear sample-plane sweep (is_clr && samples!=0) ---------
    // CLEARI writes one pattern; a multisampled image needs the same
    // sweep repeated per sample plane.  xs_q/xs_plane_q track the
    // current plane exactly like res_s_q/res_plane_q, but the plane
    // offset rides the WRITE request (do_q stays in plane-0 space and
    // d_ladj keeps advancing layers/mips unchanged).
    logic [1:0]     xs_q;              // current sample index (0..N-1)
    logic [63:0]    xs_plane_q;        // xs_q * plane_bytes (write add)
    // I2I copies shift BOTH legs: xs_s_plane_q strides the src read,
    // xs_d_plane_q the dst write (the two images may have different
    // plane strides).  xs_q is the shared sample cursor.
    logic [63:0]    xs_s_plane_q, xs_d_plane_q;
    // ---- §12.3 C/5b-r2: shared address-gen micro-engine --------------
    // Every image-state product runs on one iterative 32x32->64
    // multiplier: a micro-program ({op,dst,a,b} steps) is walked one
    // step per XCalc cycle; MUL/MAC steps take MulSteps radix cycles.
    // A product or sum exceeding 32 bits sets covf_q — the return
    // state turns it into the record's validation FAULT.
    localparam int unsigned MulSteps = 32 / MulRadixBits;
    logic [3:0]     cprog_q;           // program id
    logic [5:0]     cpc_q;             // micro-op cursor
    xf_state_e      cret_q;            // program return state
    logic           covf_q;            // any product/sum exceeded u32
    logic [31:0]    acc_q, t0_q, t1_q; // program temporaries
    logic           mrun_q;            // radix multiply in flight
    logic           mfin_q;            // 1-cycle post-multiply commit from registered mp_q!
    logic [31:0]    ma_q;              // latched multiplicand (shifted right)
    logic [63:0]    mb_q;              // latched multiplier (shifted left -> 0 variable shift!)
    logic [63:0]    mp_q;              // product accumulator
    logic [5:0]     mk_q;              // radix step
    logic [2:0]     mop_q;             // latched micro-op
    logic [3:0]     mdst_q;            // latched destination
    // sequential sRGB encode: one LUT binary-search step per cycle
    logic           sr_rdy_q;          // result latched for XClrPat
    logic [15:0]    sr_lin_q;          // linear-16 input
    logic [8:0]     sr_lo_q, sr_hi_q;
    logic [15:0]    sr_lut_q;          // LUT[lo] mirror
    logic [2:0]     sr_k_q;
    logic [7:0]     sr_res_q;
    // fragment FIFO (producer -> write leg)
    apu_dma_read_data_t ff_q [FifoDepth];
    localparam int unsigned FBits = $clog2(FifoDepth);
    logic [FBits-1:0] fwr_q, frd_q;
    logic [FBits:0]   fn_q;
    logic             fifo_space, fifo_space_q;
    assign fifo_space = fifo_space_q;

    logic is_copy, is_fill, is_upd, is_b2i, is_i2b, is_i2i, is_clr;
    logic is_img, is_rd, is_dclr;
    logic is_copy_q, is_fill_q, is_upd_q, is_upd_op_q, is_b2i_q, is_i2b_q, is_i2i_q, is_clr_q;
    logic is_img_q, is_rd_q, is_dclr_q, is_blit_op_q;
    logic reg_z_q, reg_1_q, bpp_eq_q, fmt_eq_q, blit_bad_q, cleari_bad_q, img1_m1_q;
    logic pw_nz_q, sz_nz_q, ov_s_lt_d1_q, flush_q, clr_r4_we_q;
    logic [63:0] ov_s1_q;
    logic [12:0] clr_r4_val_q;
    logic [7:0]  res_lane_ok_q;
    logic [4:0]  rg8_m_q;
    logic copy_more_q, img_more_q, ei_last_q, rem_nz_q;
    logic rg2_all1_q, rg4_all1_q, rg3_z_q, rg4_1_or_f_q;
    logic im_last_m_q, i2i_need_dst_q, cmip_more_q, xs_clr_more_q, xs_i2i_more_q, res_row_done_q;
    logic [63:0] coff_nxt_q, res_coff_nxt_q;
    logic        c_fetch_q;
    logic [18:0] xc_u_q;
    logic [31:0] xc_av_q, xc_bv_q, xc_dv_q, xc_dv_mac_q, mdst_val_q;
    logic [31:0] sbl_q, slc_q, dbl_q, dlc_q;
    logic [4:0]  clr_mrem5_q;
    logic [11:0] clr_lrem12_q;
    logic [15:0] sr_lv_q, sr_flut_q;
    logic [8:0]  sr_mid_q, sr_mid_m1_q, sr_flo_q;
    assign is_copy = is_copy_q;
    assign is_fill = is_fill_q;
    assign is_upd  = is_upd_q;
    assign is_b2i  = is_b2i_q;
    assign is_i2b  = is_i2b_q;
    assign is_i2i  = is_i2i_q;
    assign is_clr  = is_clr_q;
    assign is_dclr = is_dclr_q;
    assign is_img  = is_img_q;
    assign is_rd   = is_rd_q;

    // H-PT6: explicit assign nodes on low-fanout state_op_q (3.5 FO4 vs 15 FO4!)
    logic st_idle_w, st_done_w, st_run_w, st_req_w, st_pay_w;
    logic st_resrd_w, st_reswr_w, st_resrun_w, st_res_w, st_nofl_w, st_calc_w, st_clrp_w;
    assign st_idle_w   = (state_op_q == XIdle);
    assign st_done_w   = (state_op_q == XDone);
    assign st_run_w    = (state_op_q == XRun);
    assign st_req_w    = (state_op_q == XReq);
    assign st_pay_w    = (state_op_q == XPay) || (state_op_q == XImgRd);
    assign st_resrd_w  = (state_op_q == XResRd);
    assign st_reswr_w  = (state_op_q == XResWr);
    assign st_resrun_w = (state_op_q == XResRun);
    assign st_res_w    = (state_op_q == XResRow) || st_resrd_w || st_resrun_w ||
                         st_reswr_w || (state_op_q == XResWrD);
    assign st_nofl_w   = st_run_w || (state_op_q == XPay) ||
                         (state_op_q == XAbort) || st_idle_w;
    assign st_calc_w   = (state_op_q == XCalc);
    assign st_clrp_w   = (state_op_q == XClrPat);

    // ---- MSAA resolve averaging helpers --------------------------------
    // plane_bytes = layer_bytes >> samples is the per-sample-plane stride
    // inside one array layer (sample-planar layout).  N = 1<<samples.
    // res_bpp_w = src bytes/texel (== dst, checked upstream); res_q is
    // only set for bpp<=8 so a texel is at most one 8-byte fragment.
    wire [31:0] res_plane_bytes_w = xf_q.img0.layer_bytes >> xf_q.img0.samples;
    wire [31:0] res_n_w      = 32'd1 << xf_q.img0.samples;
    wire [15:0] res_round_w  = 16'((32'd1 << xf_q.img0.samples) >> 1);
    wire [31:0] res_bpp_w    = 32'(APU_VN_IMG_BPP[xf_q.img0.fmt[5:0]]);
    wire [7:0]  res_keep_w   = 8'hFF >> (8'(8) -
                                        8'(APU_VN_IMG_BPP[xf_q.img0.fmt[5:0]]));
    // Parallel genvar per-byte MSAA box average (round-half-up, constant-shift
    // mux instead of 8-iteration serial function + variable shift) plus a
    // registered snapshot res_avg_q latched on the XResRun->XResWr edge.
    logic [63:0] res_avg_w, res_avg_q;
    for (genvar gi = 0; gi < 8; gi++) begin : g_res_avg
      wire [15:0] sum_b = res_acc[gi] + res_round_w;
      wire [15:0] avg_b = (xf_q.img0.samples == 2'd1) ? {1'b0, sum_b[15:1]} :
                          (xf_q.img0.samples == 2'd2) ? {2'b0, sum_b[15:2]} :
                          (xf_q.img0.samples == 2'd3) ? {3'b0, sum_b[15:3]} : sum_b;
      assign res_avg_w[8*gi +: 8] = (32'(gi) >= res_bpp_w) ? 8'h00 :
                                    (|avg_b[15:8])         ? 8'hFF : avg_b[7:0];
    end

    // ---- MSAA clear sample-plane helpers -------------------------------
    // clr_msaa gates the per-sample-plane sweep; samples=0 (1x) leaves
    // xs_plane_q at 0 so the write offset is bit-identical to before.
    wire        clr_msaa         = is_clr && xf_q.img0.samples != 2'd0;
    wire [31:0] clr_plane_bytes_w = xf_q.img0.layer_bytes >> xf_q.img0.samples;
    wire [31:0] clr_n_w          = 32'd1 << xf_q.img0.samples;

    // ---- MSAA image-copy sample-plane sweep --------------------------
    // vkCmdCopyImage on a multisampled image copies every sample plane
    // (src/dst sample counts must match).  The region row/layer/mip
    // sweep re-runs once per plane; xs_s_plane_q/xs_d_plane_q carry the
    // per-side plane strides on the read/write request offsets.
    // res_q keeps its own per-texel gather; a 1x src takes the
    // bit-identical single sweep.
    wire        i2i_msaa      = is_i2i && !res_q && xf_q.img0.samples != 2'd0;
    wire [31:0] i2i_s_plane_w = xf_q.img0.layer_bytes >> xf_q.img0.samples;
    wire [31:0] i2i_d_plane_w = xf_q.img1.layer_bytes >> xf_q.img1.samples;
    wire [31:0] i2i_ns_w      = 32'd1 << xf_q.img0.samples;

    // ---- §12.3 C/5b: device image-layout helpers ----------------------
    // off(layer, mip) = layer*layer_bytes + Σ_{i<m} pitch_i*h_i,
    // pitch_m = align(max(w>>m,1)*bpp, 64) — vnfront computes the same
    // totals at vkCreateImage; per-mip bases accumulate in XImgMip.
    function automatic logic [15:0] f_mdim(input logic [15:0] d,
                                           input logic [4:0]  m);
      logic [15:0] s;
      s = d >> m;
      return s == 16'h0 ? 16'd1 : s;
    endfunction
    function automatic logic [31:0] f_mpitch(input logic [15:0] w,
                                             input logic [7:0]  fmt,
                                             input logic [4:0]  m);
      logic [15:0] dw;
      logic [31:0] rb;
      dw = f_mdim(w, m);
      // NR6/BC: a compressed row is block-columns * block-bytes, so the
      // pitch counts ceil(texels/4) blocks rather than texels.
      if (f_vn_img_is_bc(fmt))
        dw = 16'(({16'h0, dw} + 32'd3) >> 2);
      unique case (APU_VN_IMG_BPP[fmt[5:0]])
        8'd1:    rb = {16'h0, dw};
        8'd2:    rb = {15'h0, dw, 1'b0};
        8'd4:    rb = {14'h0, dw, 2'b0};
        8'd8:    rb = {13'h0, dw, 3'b0};
        8'd16:   rb = {12'h0, dw, 4'b0};
        default: rb = {14'h0, dw, 2'b0};
      endcase
      return (rb + 32'd63) & ~32'd63;
    endfunction
    // ---- CLEAR colour conversions ------------------------------------
    // fp32 -> UNORM8, clamped, round-to-nearest.  v = f*255 =
    // mant*255 * 2^(e-150); the single multiply is off the row loop.
    function automatic logic [7:0] f_f32_u8(input logic [31:0] f);
      logic [39:0] p;
      logic [8:0]  sh;
      p  = 40'({1'b1, f[22:0]}) * 40'd255;
      sh = 9'd150 - {1'b0, f[30:23]};
      if (f[31])              return 8'h00;
      if (f[30:23] >= 8'd127) return 8'hff;    // f >= 1.0 / inf / nan
      return 8'((p + (40'h1 << (sh - 9'd1))) >> sh);
    endfunction
    // fp32 -> linear 16 (round(f * 65535)) feeding the sRGB search
    function automatic logic [15:0] f_f32_l16(input logic [31:0] f);
      logic [47:0] p;
      logic [8:0]  sh;
      p  = 48'({1'b1, f[22:0]}) * 48'd65535;
      sh = 9'd150 - {1'b0, f[30:23]};
      if (f[31])              return 16'h0000;
      if (f[30:23] >= 8'd127) return 16'hffff;
      return 16'((p + (48'h1 << (sh - 9'd1))) >> sh);
    endfunction
    // fp32 -> UNORM16, clamped, round-to-nearest (D16_UNORM depth)
    function automatic logic [15:0] f_f32_u16(input logic [31:0] f);
      logic [39:0] p;
      logic [8:0]  sh;
      p  = 40'({1'b1, f[22:0]}) * 40'd65535;
      sh = 9'd150 - {1'b0, f[30:23]};
      if (f[31])              return 16'h0000;
      if (f[30:23] == 8'h00)  return 16'h0000;
      if (f[30:23] >= 8'd127) return 16'hFFFF;
      return 16'((p + (40'h1 << (sh - 9'd1))) >> sh);
    endfunction
    // legal depth-clear formats: D32_SFLOAT stores the fp32 bits raw,
    // D16_UNORM the converted UNORM16; D24S8 has no TRANSFER_DST
    function automatic logic f_is_dfmt(input logic [7:0] f);
      return f == 8'(APU_IMG_FMT_D32_SFLOAT) ||
             f == 8'(APU_IMG_FMT_D16_UNORM);
    endfunction
    // linear16 -> sRGB byte is sequential in XSrEnc: one LUT
    // binary-search step per cycle (APU_SRGB_TO_LIN[mid]), same
    // "nearest entry, ties upward" rule as srgb_lut.py::lin16_to_srgb8.
    //
    // ---- shared iterative multiplier / micro-programs -----------------
    // micro-op word {op[2:0], dst[3:0], a[5:0], b[5:0]}:
    //   SET  dst = a            ADD  dst += a        SUB dst -= a
    //   MUL  dst = a*b          MAC  dst += a*b      MULNF = MUL, no
    //   overflow flag (buffer-side layer-skip term — legitimately
    //   ignored at layerCount == 1, so its product may exceed u32)
    // Every other product/sum saturates covf_q when it exceeds 32 bits.
    localparam logic [2:0] COP_END = 3'd0, COP_SET = 3'd1,
                           COP_ADD = 3'd2, COP_SUB = 3'd3,
                           COP_MUL = 3'd4, COP_MAC = 3'd5,
                           COP_MULNF = 3'd6;
    localparam logic [3:0] CD_ACC = 4'd0, CD_T0 = 4'd1, CD_T1 = 4'd2,
                           CD_SO = 4'd3, CD_DO = 4'd4, CD_SRST = 4'd5,
                           CD_SLAD = 4'd6, CD_DRST = 4'd7,
                           CD_DLAD = 4'd8, CD_RSZ = 4'd9,
                           CD_RROWS = 4'd10, CD_RLAYS = 4'd11,
                           CD_IMACC = 4'd12;
    // operand selects: 0/1 constants, 2..19 -> rg_q[0..17], then the
    // derived sources below; 38..40 read the temporaries back
    localparam logic [5:0] CO_ZERO = 6'd0, CO_ONE = 6'd1,
                           CO_RL = 6'd20, CO_IH = 6'd21,
                           CO_BPP = 6'd22, CO_LB0 = 6'd23,
                           CO_LB1 = 6'd24, CO_IMOFF = 6'd25,
                           CO_IMPT = 6'd26, CO_DMOFF = 6'd27,
                           CO_DMPT = 6'd28, CO_IMW = 6'd29,
                           CO_IMH = 6'd30, CO_IHH = 6'd31,
                           CO_RG12M1 = 6'd32, CO_RG15M1 = 6'd33,
                           CO_IMHM1 = 6'd34, CO_RG7M1 = 6'd35,
                           CO_PT = 6'd36, CO_HM2 = 6'd37,
                           CO_ACC = 6'd38, CO_T0 = 6'd39,
                           CO_T1 = 6'd40;
    // program ids: the operand-bound check, the four seed layouts and
    // the mip-offset accumulation
    localparam logic [3:0] CP_NEED = 4'd0, CP_B2I = 4'd1,
                           CP_I2B = 4'd2, CP_I2I = 4'd3,
                           CP_CLR = 4'd4, CP_MIP = 4'd5;
    // derived micro-engine sources (image operand geometry)
    logic [15:0] cwl_iw, cwl_ih, cwl_hm, cwl_hb;
    logic [31:0] crl, cih, cbpp;
    assign cwl_iw = im_dst_q ? xf_q.img1.w : xf_q.img0.w;
    assign cwl_ih = im_dst_q ? xf_q.img1.h : xf_q.img0.h;
    assign cwl_hm = f_mdim(cwl_ih, im_m_q);
    // NR6/BC: mip plane height counts block-rows ceil(h/4); cwl_hm stays
    // texel-height for the row/bounds walkers that consume im_hm_q.
    assign cwl_hb = f_vn_img_is_bc(im_dst_q ? xf_q.img1.fmt : xf_q.img0.fmt)
                  ? 16'(({16'h0, cwl_hm} + 32'd3) >> 2) : cwl_hm;
    assign crl = rg_q[2] != 32'h0 ? rg_q[2] : rg_q[11];
    assign cih = rg_q[3] != 32'h0 ? rg_q[3] : rg_q[12];
    assign cbpp = 32'(APU_VN_IMG_BPP[xf_q.img0.fmt[5:0]]);

    function automatic logic [31:0] f_cop(input logic [5:0] s);
      if (s >= 6'd2 && s <= 6'd19) return rg_q[5'(s - 6'd2)];
      case (s)
        CO_ZERO:   return 32'h0;
        CO_ONE:    return 32'd1;
        CO_RL:     return crl;
        CO_IH:     return cih;
        CO_BPP:    return cbpp;
        CO_LB0:    return xf_q.img0.layer_bytes;
        CO_LB1:    return xf_q.img1.layer_bytes;
        CO_IMOFF:  return im_off_q;
        CO_IMPT:   return im_pitch_q;
        CO_DMOFF:  return dm_off_q;
        CO_DMPT:   return dm_pitch_q;
        CO_IMW:    return 32'(im_wm_q);
        CO_IMH:    return 32'(im_hm_q);
        CO_IHH:    return cih - rg_q[12] + 32'd1;
        CO_RG12M1: return rg_q[12] - 32'd1;
        CO_RG15M1: return rg_q[15] - 32'd1;
        CO_IMHM1:  return 32'(im_hm_q) - 32'd1;
        CO_RG7M1:  return rg_q[7] - 32'd1;
        CO_PT:     return f_mpitch(cwl_iw,
                                   im_dst_q ? xf_q.img1.fmt
                                            : xf_q.img0.fmt, im_m_q);
        CO_HM2:    return 32'(cwl_hb);
        CO_ACC:    return acc_q;
        CO_T0:     return t0_q;
        CO_T1:     return t1_q;
        default:   return 32'h0;
      endcase
    endfunction
    function automatic logic [31:0] f_cdst(input logic [3:0] d);
      case (d)
        CD_ACC:   return acc_q;
        CD_T0:    return t0_q;
        CD_T1:    return t1_q;
        CD_SO:    return so_q[31:0];
        CD_DO:    return do_q[31:0];
        CD_SRST:  return s_rstep_q;
        CD_SLAD:  return s_ladj_q;
        CD_DRST:  return d_rstep_q;
        CD_DLAD:  return d_ladj_q;
        CD_RSZ:   return r_sz_q;
        CD_RROWS: return r_rows_q;
        CD_RLAYS: return r_lays_q;
        CD_IMACC: return im_acc_q;
        default:  return 32'h0;
      endcase
    endfunction
    task automatic f_cwb(input logic [3:0]  d,
                         input logic [31:0] v);
      unique case (d)
        CD_ACC:   acc_q <= v;
        CD_T0:    t0_q <= v;
        CD_T1:    t1_q <= v;
        CD_SO:    so_q <= {32'h0, v};
        CD_DO:    do_q <= {32'h0, v};
        CD_SRST:  s_rstep_q <= v;
        CD_SLAD:  s_ladj_q <= v;
        CD_DRST:  d_rstep_q <= v;
        CD_DLAD:  d_ladj_q <= v;
        CD_RSZ:   r_sz_q <= v;
        CD_RROWS: r_rows_q <= v;
        CD_RLAYS: r_lays_q <= v;
        CD_IMACC: im_acc_q <= v;
        default: ;
      endcase
    endtask
    // micro-program ROM — one {op,dst,a,b} word per step.  B2I/I2B
    // bounds: need = bo + w*bpp + (h-1)*rl*bpp + (L-1)*ih*rl*bpp.
    // Buffer-side seeds: base = bo (rg1==0 is checked upstream),
    // rstep = rl*bpp, ladj = (ih-h+1)*rl*bpp (MULNF — dead term at
    // layerCount==1).  Image-side seeds: layer*lb + mip_off +
    // y*pitch + x*bpp, rstep = pitch, ladj = lb-(rows-1)*pitch.
    function automatic logic [18:0] f_uop(input logic [3:0] p,
                                          input logic [5:0] c);
      logic [18:0] r;
      r = {COP_END, 4'h0, 6'h0, 6'h0};
      case (p)
        CP_NEED: case (c)
          6'd0: r = {COP_MUL, CD_T0, CO_RG7M1,  CO_IH};
          6'd1: r = {COP_MUL, CD_T0, CO_T0,     CO_RL};
          6'd2: r = {COP_MUL, CD_T0, CO_T0,     CO_BPP};
          6'd3: r = {COP_SET, CD_ACC, 6'd2,     CO_ZERO};
          6'd4: r = {COP_ADD, CD_ACC, CO_T0,    CO_ZERO};
          6'd5: r = {COP_MUL, CD_T0, CO_RG12M1, CO_RL};
          6'd6: r = {COP_MUL, CD_T0, CO_T0,     CO_BPP};
          6'd7: r = {COP_ADD, CD_ACC, CO_T0,    CO_ZERO};
          6'd8: r = {COP_MAC, CD_ACC, 6'd13,    CO_BPP};
          default: ;
        endcase
        CP_B2I: case (c)
          6'd0:  r = {COP_MUL,   CD_RSZ,   6'd13,    CO_BPP};
          6'd1:  r = {COP_SET,   CD_RROWS, 6'd14,    CO_ZERO};
          6'd2:  r = {COP_SET,   CD_RLAYS, 6'd9,     CO_ZERO};
          6'd3:  r = {COP_SET,   CD_SO,    6'd2,     CO_ZERO};
          6'd4:  r = {COP_MUL,   CD_SRST,  CO_RL,    CO_BPP};
          6'd5:  r = {COP_MULNF, CD_T0,    CO_IHH,   CO_RL};
          6'd6:  r = {COP_MULNF, CD_SLAD,  CO_T0,    CO_BPP};
          6'd7:  r = {COP_MUL,   CD_DO,    6'd8,     CO_LB0};
          6'd8:  r = {COP_MAC,   CD_DO,    6'd11,    CO_IMPT};
          6'd9:  r = {COP_MAC,   CD_DO,    6'd10,    CO_BPP};
          6'd10: r = {COP_ADD,   CD_DO,    CO_IMOFF, CO_ZERO};
          6'd11: r = {COP_SET,   CD_DRST,  CO_IMPT,  CO_ZERO};
          6'd12: r = {COP_MUL,   CD_T0,    CO_RG12M1, CO_IMPT};
          6'd13: r = {COP_SET,   CD_DLAD,  CO_LB0,   CO_ZERO};
          6'd14: r = {COP_SUB,   CD_DLAD,  CO_T0,    CO_ZERO};
          default: ;
        endcase
        CP_I2B: case (c)
          6'd0:  r = {COP_MUL,   CD_RSZ,   6'd13,    CO_BPP};
          6'd1:  r = {COP_SET,   CD_RROWS, 6'd14,    CO_ZERO};
          6'd2:  r = {COP_SET,   CD_RLAYS, 6'd9,     CO_ZERO};
          6'd3:  r = {COP_SET,   CD_DO,    6'd2,     CO_ZERO};
          6'd4:  r = {COP_MUL,   CD_DRST,  CO_RL,    CO_BPP};
          6'd5:  r = {COP_MULNF, CD_T0,    CO_IHH,   CO_RL};
          6'd6:  r = {COP_MULNF, CD_DLAD,  CO_T0,    CO_BPP};
          6'd7:  r = {COP_MUL,   CD_SO,    6'd8,     CO_LB0};
          6'd8:  r = {COP_MAC,   CD_SO,    6'd11,    CO_IMPT};
          6'd9:  r = {COP_MAC,   CD_SO,    6'd10,    CO_BPP};
          6'd10: r = {COP_ADD,   CD_SO,    CO_IMOFF, CO_ZERO};
          6'd11: r = {COP_SET,   CD_SRST,  CO_IMPT,  CO_ZERO};
          6'd12: r = {COP_MUL,   CD_T0,    CO_RG12M1, CO_IMPT};
          6'd13: r = {COP_SET,   CD_SLAD,  CO_LB0,   CO_ZERO};
          6'd14: r = {COP_SUB,   CD_SLAD,  CO_T0,    CO_ZERO};
          default: ;
        endcase
        CP_I2I: case (c)
          6'd0:  r = {COP_MUL,   CD_RSZ,   6'd16,    CO_BPP};
          6'd1:  r = {COP_SET,   CD_RROWS, 6'd17,    CO_ZERO};
          6'd2:  r = {COP_SET,   CD_RLAYS, 6'd5,     CO_ZERO};
          6'd3:  r = {COP_MUL,   CD_SO,    6'd4,     CO_LB0};
          6'd4:  r = {COP_MAC,   CD_SO,    6'd7,     CO_IMPT};
          6'd5:  r = {COP_MAC,   CD_SO,    6'd6,     CO_BPP};
          6'd6:  r = {COP_ADD,   CD_SO,    CO_IMOFF, CO_ZERO};
          6'd7:  r = {COP_SET,   CD_SRST,  CO_IMPT,  CO_ZERO};
          6'd8:  r = {COP_MUL,   CD_T0,    CO_RG15M1, CO_IMPT};
          6'd9:  r = {COP_SET,   CD_SLAD,  CO_LB0,   CO_ZERO};
          6'd10: r = {COP_SUB,   CD_SLAD,  CO_T0,    CO_ZERO};
          6'd11: r = {COP_MUL,   CD_DO,    6'd11,    CO_LB1};
          6'd12: r = {COP_MAC,   CD_DO,    6'd14,    CO_DMPT};
          6'd13: r = {COP_MAC,   CD_DO,    6'd13,    CO_BPP};
          6'd14: r = {COP_ADD,   CD_DO,    CO_DMOFF, CO_ZERO};
          6'd15: r = {COP_SET,   CD_DRST,  CO_DMPT,  CO_ZERO};
          6'd16: r = {COP_MUL,   CD_T0,    CO_RG15M1, CO_DMPT};
          6'd17: r = {COP_SET,   CD_DLAD,  CO_LB1,   CO_ZERO};
          6'd18: r = {COP_SUB,   CD_DLAD,  CO_T0,    CO_ZERO};
          default: ;
        endcase
        CP_CLR: case (c)
          6'd0:  r = {COP_MUL, CD_RSZ,   CO_IMW,   CO_BPP};
          6'd1:  r = {COP_SET, CD_RROWS, CO_IMH,   CO_ZERO};
          6'd2:  r = {COP_SET, CD_RLAYS, 6'd6,     CO_ZERO};
          6'd3:  r = {COP_SET, CD_SO,    CO_ZERO,  CO_ZERO};
          6'd4:  r = {COP_SET, CD_SRST,  CO_ZERO,  CO_ZERO};
          6'd5:  r = {COP_SET, CD_SLAD,  CO_ZERO,  CO_ZERO};
          6'd6:  r = {COP_MUL, CD_DO,    6'd5,     CO_LB0};
          6'd7:  r = {COP_ADD, CD_DO,    CO_IMOFF, CO_ZERO};
          6'd8:  r = {COP_SET, CD_DRST,  CO_IMPT,  CO_ZERO};
          6'd9:  r = {COP_MUL, CD_T0,    CO_IMHM1, CO_IMPT};
          6'd10: r = {COP_SET, CD_DLAD,  CO_LB0,   CO_ZERO};
          6'd11: r = {COP_SUB, CD_DLAD,  CO_T0,    CO_ZERO};
          default: ;
        endcase
        CP_MIP: case (c)
          6'd0: r = {COP_MAC, CD_IMACC, CO_PT, CO_HM2};
          default: ;
        endcase
        default: ;
      endcase
      return r;
    endfunction
    // fp32 -> fp16, round-to-nearest-even, denormal + carry-into-
    // exponent handling; |f| >= 65520 saturates to inf, |f| < 2^-25
    // and exact 2^-25 flush to zero (RNE boundary).
    function automatic logic [15:0] f_f32_f16(input logic [31:0] f);
      logic        s;
      logic [7:0]  e;
      logic [10:0] mr;
      logic [9:0]  sh;
      logic [23:0] m, msh, half;
      s = f[31]; e = f[30:23];
      if (e == 8'hff)
        return {s, 5'h1f, |f[22:0] ? 10'h1 : 10'h0};
      if (e >= 8'd143) return {s, 5'h1f, 10'h0};
      if (e < 8'd102)  return {s, 15'h0};
      m = {1'b1, f[22:0]};
      if (e >= 8'd113) begin
        // normal fp16: exponent field e-112 in [1,30], RNE 23->10
        mr = {1'b0, f[22:13]} +
             (f[12] && (|f[11:0] || f[13]) ? 11'd1 : 11'd0);
        return {s, 15'({5'(e - 8'd112), 10'h0} + {4'h0, mr})};
      end
      // denormal: D = RNE(m / 2^(126-e)); a carry into bit 10 folds
      // into exponent bit 0, giving min-normal naturally
      sh   = 10'(8'd126 - e);                    // e in [102,112]
      half = 24'h1 << (sh - 10'd1);
      msh  = m >> sh;
      if ((m & half) != 24'h0 &&
          ((m & (half - 24'h1)) != 24'h0 || msh[0]))
        msh = msh + 24'd1;
      return {s, 15'(msh[10:0])};
    endfunction
    // replicate the packed texel (low bpp*8 bits) across 16 bytes
    function automatic logic [127:0] f_rep16(input logic [127:0] t,
                                             input logic [3:0]  bsh);
      case (bsh)                    // bsh = log2(bytes-per-texel)
        4'd0:    return {16{t[7:0]}};
        4'd1:    return {8{t[15:0]}};
        4'd2:    return {4{t[31:0]}};
        4'd3:    return {2{t[63:0]}};
        default: return t;
      endcase
    endfunction
    // ceil-log2 of a small power-of-two byte count
    function automatic logic [3:0] f_l2(input logic [7:0] v);
      case (v)
        8'd1:    return 4'd0;
        8'd2:    return 4'd1;
        8'd4:    return 4'd2;
        8'd8:    return 4'd3;
        default: return 4'd4;
      endcase
    endfunction

    // ---- DMA pair ------------------------------------------------------
    // the read map covers the buffer operand (COPY/B2I) or the source
    // image (I2B/I2I); the write map the buffer (COPY/I2B/FILL/UPDATE)
    // or the destination image (B2I/CLEAR: img0, I2I: img1)
    logic [31:0] rd_op_base, rd_op_size, wr_op_base, wr_op_size;
    assign rd_op_base = is_b2i || is_copy ? xf_q.src_base
                                          : xf_q.img0.base;
    assign rd_op_size = is_b2i || is_copy ? xf_q.src_size
                                          : xf_q.img0.size;
    assign wr_op_base = is_i2i ? xf_q.img1.base
                        : is_b2i || is_clr ? xf_q.img0.base
                                           : xf_q.dst_base;
    assign wr_op_size = is_i2i ? xf_q.img1.size
                        : is_b2i || is_clr ? xf_q.img0.size
                                           : xf_q.dst_size;
    apu_dma_mapping_t rd_map, wr_map;
    assign rd_map = '{valid: 1'b1, permissions: 2'b01,
                     resource_id: 32'h1, context_id: 32'h0, epoch: 32'h0,
                     base:  ap_base_i + 64'(rd_op_base),
                     bytes: 64'(rd_op_size)};
    assign wr_map = '{valid: 1'b1, permissions: 2'b10,
                     resource_id: 32'h1, context_id: 32'h0, epoch: 32'h0,
                     base:  ap_base_i + 64'(wr_op_base),
                     bytes: 64'(wr_op_size)};

    logic               kill;
    assign kill = flush_i || xf_fault_q;

    logic               rd_req_v, rd_req_rdy;
    apu_dma_read_req_t  rd_req;
    logic               rd_dv, rd_dr;
    apu_dma_read_data_t rd_data;
    logic               rd_cpl_v, rd_idle, rd_fault;
    apu_dma_read_cpl_t  rd_cpl;
    logic               wr_req_v, wr_req_rdy;
    apu_dma_write_req_t wr_req;
    logic               wr_dv, wr_dr;
    apu_dma_read_data_t wr_data;
    logic               wr_cpl_v, wr_idle, wr_fault;
    apu_dma_write_cpl_t wr_cpl;
    apu_dma_axi_req_t   rd_axi, wr_axi;

    assign rd_req = '{resource_id: 32'h1, context_id: 32'h0, epoch: 32'h0,
                     // MSAA resolve: res_plane_q strides the read into the
                     // current sample plane; i2i_msaa does the same for a
                     // plain image copy.  0 for every other op/mode.
                     offset: so_q + coff_q + (res_q ? res_plane_q : 64'h0)
                                          + (i2i_msaa ? xs_s_plane_q
                                                      : 64'h0),
                     bytes: sblit_q ? sb_srclen_q : csz_q,
                     tag: {48'h0, ei_q}};
    assign wr_req = '{resource_id: 32'h1, context_id: 32'h0, epoch: 32'h0,
                     offset: (is_copy || is_img) ?
                                 (do_q + coff_q +
                                  (clr_msaa ? xs_plane_q : 64'h0) +
                                  (i2i_msaa ? xs_d_plane_q : 64'h0))
                                                 : (hoff_q + coff_q),
                     bytes: sblit_q ? sb_dstlen_q : csz_q,
                     tag: {48'h0, ei_q}};

    g6lc_apu_dma_read #(.ApuCfg(XCfg)) i_rd (
      .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
      .enable_i(1'b1), .cancel_i(kill),
      .req_valid_i(rd_req_v), .req_ready_o(rd_req_rdy), .req_i(rd_req),
      .mapping_i(rd_map),
      .data_valid_o(rd_dv), .data_ready_i(rd_dr), .data_o(rd_data),
      .cpl_valid_o(rd_cpl_v), .cpl_ready_i(1'b1), .cpl_o(rd_cpl),
      .idle_o(rd_idle), .bus_fault_o(rd_fault),
      .axi_req_o(rd_axi), .axi_rsp_i(axi_rsp_i));

    g6lc_apu_dma_write #(.ApuCfg(XCfg)) i_wr (
      .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
      .enable_i(1'b1), .cancel_i(kill),
      .req_valid_i(wr_req_v), .req_ready_o(wr_req_rdy), .req_i(wr_req),
      .mapping_i(wr_map),
      .data_valid_i(wr_dv), .data_ready_o(wr_dr), .data_i(wr_data),
      .cpl_valid_o(wr_cpl_v), .cpl_ready_i(1'b1), .cpl_o(wr_cpl),
      .idle_o(wr_idle), .bus_fault_o(wr_fault),
      .axi_req_o(wr_axi), .axi_rsp_i(axi_rsp_i));

    // read leg drives AR/R only; write leg drives AW/W/B only — unioned
    // onto the single AXI master the join carries downstream
    always_comb begin
      axi_req_o          = '0;
      axi_req_o.ar_valid = rd_axi.ar_valid;
      axi_req_o.ar       = rd_axi.ar;
      axi_req_o.r_ready  = rd_axi.r_ready;
      axi_req_o.aw_valid = wr_axi.aw_valid;
      axi_req_o.aw       = wr_axi.aw;
      axi_req_o.w_valid  = wr_axi.w_valid;
      axi_req_o.w        = wr_axi.w;
      axi_req_o.b_ready  = wr_axi.b_ready;
    end

    // ---- producers -> fragment FIFO -> write leg -----------------------
    // COPY + image copies: reader fragments pass through (offset/last
    // are already chunk-relative and the formats match).  FILL: pattern
    // words.  CLEAR: the packed clear texel repeated over the row.
    // UPDATE: pairs of PAYREAD words assembled into fragments.
    // `crem` = bytes left to feed for the in-flight chunk request.
    logic [31:0]        crem, crem_q;
    logic               crem_nz_q, crem_ge8_q, crem_le8_q;
    logic [63:0]        next_rem_q, hdr_eff_q, hdr_drem_q;
    logic               hdr_bad_q, chk_vok_q, row_more_q, reg_more_q;
    logic [31:0]        clr_mrem_q, clr_lrem_q;
    logic               discard, fill_go, upd_go, clr_go;
    logic               fifo_push, fifo_pop;
    apu_dma_read_data_t push_frag;
    logic [3:0]         upd_n;
    assign crem    = crem_q;
    assign upd_n   = crem_ge8_q ? 4'd8 : {1'b0, crem_q[2:0]};
    assign discard = xf_fault_q || flush_i;

    assign fill_go = st_run_w && is_fill && crem_nz_q &&
                     fifo_space && !discard;
    assign clr_go  = st_run_w && is_clr && crem_nz_q &&
                     fifo_space && !discard;
    assign upd_go  = st_run_w && is_upd && crem_nz_q &&
                     !up_ph_q && !up_v_q && !pay_fly_q &&
                     fifo_space && !discard;

    logic        sb_go;
    logic [31:0] sb_tx;
    assign sb_go = sblit_q && sb_have_q && fifo_space;
    assign sb_tx = sb_k_q[0] ? sb_frag_q.data[63:32]
                             : sb_frag_q.data[31:0];

    assign fifo_push = (st_run_w && !discard &&
        (((is_rd && !sblit_q) && rd_dv && fifo_space) || sb_go ||
         fill_go || clr_go ||
         (is_upd && up_v_q && fifo_space))) ||
        (res_q && st_reswr_w && !res_wrp_q && fifo_space);

    // Low-FO4 shift-add helper replacing all 9 raw `* 16'd6` multipliers (43.10 -> <34 FO4!)
    function automatic logic [15:0] f_pay6(
        input logic [31:0] base, input logic [15:0] idx, input logic [15:0] off);
      return base[15:0] + ({idx[13:0], 2'b00} + {idx[14:0], 1'b0}) + off;
    endfunction

    // CLEAR fragment: the packed-texel pattern at the fragment's byte
    // offset — rows start 64 B-aligned so the pattern phase within a
    // 16 B pair is fixed at csent_q[3]
    function automatic logic [63:0] f_clr_frag(input logic [31:0] off);
      return off[3] ? clr_pat_q[127:64] : clr_pat_q[63:0];
    endfunction

    // Algebraic identity: csent_q + min(8, crem) == csz_q  <=>  crem <= 32'd8!
    // Constant 8-entry tail keep-mask LUT eliminates barrel shift + sub!
    wire       crem_ge8_w  = crem_ge8_q;
    wire       crem_last_w = crem_le8_q;
    logic [7:0] clr_tail_keep_w;
    always_comb begin
      unique case (crem[2:0])
        3'd1: clr_tail_keep_w = 8'h01;
        3'd2: clr_tail_keep_w = 8'h03;
        3'd3: clr_tail_keep_w = 8'h07;
        3'd4: clr_tail_keep_w = 8'h0F;
        3'd5: clr_tail_keep_w = 8'h1F;
        3'd6: clr_tail_keep_w = 8'h3F;
        3'd7: clr_tail_keep_w = 8'h7F;
        default: clr_tail_keep_w = 8'hFF;
      endcase
    end

    // A104 mutually-exclusive one-hot OR for push_frag (eliminates 6-arm PriorityMux = -15 FO4!)
    wire pf_m_res = res_q && st_reswr_w;
    wire pf_m_sb  = !pf_m_res && sblit_q;
    wire pf_m_rd  = !pf_m_res && !sblit_q && is_rd;
    wire pf_m_fl  = !pf_m_res && !sblit_q && !is_rd && is_fill;
    wire pf_m_cl  = !pf_m_res && !sblit_q && !is_rd && !is_fill && is_clr;
    wire pf_m_up  = !pf_m_res && !sblit_q && !is_rd && !is_fill && !is_clr;
    wire [31:0] sb_poff_w = {sb_frag_q.offset[30:0], 1'b0} + {23'h0, sb_k_q, 3'b0};
    wire        sb_plst_w = ((sb_poff_w + 32'd8) == sb_dstlen_q);
    wire [63:0] fl_pdat_w = crem_ge8_w ? {2{fill_q}} : {32'h0, fill_q};
    wire [7:0]  fl_pkep_w = crem_ge8_w ? 8'hff : 8'h0f;
    wire [63:0] cl_pdat_w = f_clr_frag(csent_q);
    wire [7:0]  cl_pkep_w = crem_ge8_w ? 8'hff : clr_tail_keep_w;

    always_comb begin
      push_frag.data   = ({64{pf_m_res}} & res_avg_q)     |
                         ({64{pf_m_sb}}  & {sb_tx, sb_tx})|
                         ({64{pf_m_rd}}  & rd_data.data)  |
                         ({64{pf_m_fl}}  & fl_pdat_w)     |
                         ({64{pf_m_cl}}  & cl_pdat_w)     |
                         ({64{pf_m_up}}  & up_frag_q.data);
      push_frag.keep   = ({8{pf_m_res}}  & res_keep_w)    |
                         ({8{pf_m_sb}}   & 8'hff)         |
                         ({8{pf_m_rd}}   & rd_data.keep)  |
                         ({8{pf_m_fl}}   & fl_pkep_w)     |
                         ({8{pf_m_cl}}   & cl_pkep_w)     |
                         ({8{pf_m_up}}   & up_frag_q.keep);
      push_frag.offset = ({32{pf_m_sb}}  & sb_poff_w)     |
                         ({32{pf_m_rd}}  & rd_data.offset)|
                         ({32{pf_m_fl | pf_m_cl}} & csent_q) |
                         ({32{pf_m_up}}  & up_frag_q.offset);
      push_frag.last   = pf_m_res                         |
                         (pf_m_sb & sb_plst_w)            |
                         (pf_m_rd & rd_data.last)         |
                         ((pf_m_fl | pf_m_cl) & crem_last_w) |
                         (pf_m_up & up_frag_q.last);
    end

    // read leg drains into the FIFO; under fault/flush it still consumes
    // beats (into /dev/null) so an in-flight burst always retires.  The
    // scaled expander holds one src fragment, so it only accepts the next
    // when the current one is fully expanded (!sb_have_q).
    assign rd_dr = ((state_q == XRun || state_q == XAbort) &&
                    (sblit_q ? (!sb_have_q || discard)
                             : (fifo_space || discard))) ||
                   // MSAA resolve: drain every sample-plane fragment into
                   // res_acc (XAbort above still covers fault/flush drain).
                   (res_q && state_q == XResRun);
    assign wr_dv    = fn_q != '0;
    assign wr_data  = ff_q[frd_q];
    assign fifo_pop = wr_dv && wr_dr;

    // ---- PAYREAD port --------------------------------------------------
    // XPay (region/operand fetches) and XRun (UPDATE data words) share
    // the requester; at most one is active at a time.
    assign op_cpl_ready_o = 1'b1;
    assign op_req_o = '{op: APU_OBJPAY_OP_READ, addr: pay_adr_q,
                       words: '0, wdata: '0};

    assign busy_o    = ~st_idle_w;
    assign done_o    = st_done_w;
    assign done_pl_o = '{code: xf_fault_q ? 8'(APU_SH_DONE_FAULT)
                                         : 8'(APU_SH_DONE_OK),
                         wave: '0, pc: '0, robust: '0, work_id: '0};

    logic rd_settled, wr_settled;
    assign rd_settled = rd_done_q || !rd_iss_q || rd_fault;
    assign wr_settled = wr_done_q || !wr_iss_q || wr_fault;

    assign op_req_valid_o = !pay_fly_op_q &&
                            (st_pay_w ||
                             (st_run_w && is_upd_op_q &&
                              (up_ph_op_q || (crem_nz_q && !up_v_op_q && fifo_space_q && !xf_fault_op_q && !flush_q))));
    assign rd_req_v = !rd_iss_q && !xf_fault_q && !flush_i &&
                      ((st_req_w && is_rd) || (res_q && st_resrd_w));
    assign wr_req_v = !wr_iss_q && !xf_fault_q && !flush_i &&
                      (st_req_w || (res_q && st_reswr_w));

    // ---- low-FO4 hoisted combinational helpers (zero blocking locals in always_ff) ----
    wire [63:0] hdr_eff_w = (is_fill && hsz_q == WHOLE)
                            ? (hoff_q >= 64'(xf_q.dst_size) ? 64'h0
                               : ((64'(xf_q.dst_size) - hoff_q) & ~64'h3))
                            : hsz_q;

    wire [31:0] bl_ex_w  = rg_q[7]  - rg_q[4];
    wire [31:0] bl_ey_w  = rg_q[8]  - rg_q[5];
    wire [31:0] bl_ez_w  = rg_q[9]  - rg_q[6];
    wire [31:0] bl_dex_w = rg_q[17] - rg_q[14];
    wire [31:0] bl_dey_w = rg_q[18] - rg_q[15];
    wire [31:0] bl_dez_w = rg_q[19] - rg_q[16];
    wire        bl_sok_w = xf_q.regions == 16'd1 &&
                           bl_dex_w == bl_ex_w + bl_ex_w && bl_dey_w == bl_ey_w + bl_ey_w &&
                           bl_ez_w == 32'd1 && bl_dez_w == 32'd1 &&
                           rg_q[4] == 32'h0 && rg_q[5] == 32'h0 && rg_q[6] == 32'h0 &&
                           rg_q[14] == 32'h0 && rg_q[15] == 32'h0 && rg_q[16] == 32'h0 &&
                           rg_q[1] == 32'h0 && rg_q[11] == 32'h0 &&
                           rg_q[2] == 32'h0 && rg_q[3] == 32'd1 &&
                           rg_q[12] == 32'h0 && rg_q[13] == 32'd1 &&
                           rg_q[0] == 32'd1 && rg_q[10] == 32'd1 &&
                           cbpp == 32'd4 && bl_ex_w >= 32'd1 && bl_ey_w >= 32'd1 &&
                           32'(APU_VN_IMG_BPP[xf_q.img1.fmt[5:0]]) == 32'd4 &&
                           xf_q.img0.fmt == xf_q.img1.fmt &&
                           bl_ex_w  <= 32'(f_mdim(xf_q.img0.w, 5'd0)) &&
                           bl_ey_w  <= 32'(f_mdim(xf_q.img0.h, 5'd0)) &&
                           bl_dex_w <= 32'(f_mdim(xf_q.img1.w, 5'd0)) &&
                           bl_dey_w <= 32'(f_mdim(xf_q.img1.h, 5'd0)) &&
                           {bl_ex_w[29:0], 2'b0}  <= 32'(ChunkMax) &&
                           {bl_dex_w[29:0], 2'b0} <= 32'(ChunkMax);

    wire [31:0] chk_sbl_w = is_i2i ? (xf_q.img0.itype == 2'd2 ? rg_q[6]  : rg_q[2])
                          : (is_b2i || is_i2b) ? (xf_q.img0.itype == 2'd2 ? rg_q[10] : rg_q[6]) : 32'h0;
    wire [31:0] chk_slc_w = is_i2i ? (xf_q.img0.itype == 2'd2 ? rg_q[16] : rg_q[3])
                          : (is_b2i || is_i2b) ? (xf_q.img0.itype == 2'd2 ? rg_q[13] : rg_q[7]) : 32'h0;
    wire [31:0] chk_dbl_w = is_i2i ? (xf_q.img1.itype == 2'd2 ? rg_q[13] : rg_q[9])  : 32'h0;
    wire [31:0] chk_dlc_w = is_i2i ? (xf_q.img1.itype == 2'd2 ? rg_q[16] : rg_q[10]) : 32'h0;
    wire [15:0] chk_wm_w  = f_mdim(xf_q.img0.w, is_i2i ? 5'(rg_q[1][4:0]) : 5'(rg_q[5][4:0]));
    wire [15:0] chk_hm_w  = f_mdim(xf_q.img0.h, is_i2i ? 5'(rg_q[1][4:0]) : 5'(rg_q[5][4:0]));
    wire        chk_vok_w = is_clr ? (
                   rg_q[0] == (is_dclr ? 32'd2 : 32'd1) &&
                   (rg_q[2] == 32'hFFFF_FFFF ? rg_q[1] < 32'(xf_q.img0.mips)
                      : (rg_q[2] >= 32'd1 && rg_q[1] + rg_q[2] <= 32'(xf_q.img0.mips))) &&
                   (xf_q.img0.itype == 2'd2
                      ? (rg_q[3] == 32'h0 && (rg_q[4] == 32'd1 || rg_q[4] == 32'hFFFF_FFFF))
                      : (rg_q[4] == 32'hFFFF_FFFF ? rg_q[3] < 32'(xf_q.img0.layers)
                           : (rg_q[4] >= 32'd1 && rg_q[3] + rg_q[4] <= 32'(xf_q.img0.layers)))))
                 : is_i2i ? (
                   rg_q[0] == 32'd1 && rg_q[7] == 32'd1 &&
                   rg_q[1] < 32'(xf_q.img0.mips) && rg_q[8] < 32'(xf_q.img1.mips) &&
                   chk_slc_w >= 32'd1 && chk_slc_w == chk_dlc_w &&
                   chk_sbl_w + chk_slc_w <= 32'(xf_q.img0.layers) &&
                   chk_dbl_w + chk_dlc_w <= 32'(xf_q.img1.layers) &&
                   (xf_q.img0.itype == 2'd2 || (rg_q[6] == 32'h0 && rg_q[16] == 32'd1)) &&
                   (xf_q.img1.itype == 2'd2 || (rg_q[13] == 32'h0 && rg_q[16] == 32'd1)) &&
                   rg_q[14] >= 32'd1 && rg_q[15] >= 32'd1 &&
                   (xf_q.img0.itype == 2'd2 || rg_q[16] == 32'd1) &&
                   rg_q[4] + rg_q[14] <= 32'(chk_wm_w) && rg_q[5] + rg_q[15] <= 32'(chk_hm_w) &&
                   rg_q[11] + rg_q[14] <= 32'(f_mdim(xf_q.img1.w, 5'(rg_q[8][4:0]))) &&
                   rg_q[12] + rg_q[15] <= 32'(f_mdim(xf_q.img1.h, 5'(rg_q[8][4:0]))))
                 : ((rg_q[4] == 32'd1 || rg_q[4] == 32'd2) &&
                   rg_q[5] < 32'(xf_q.img0.mips) && chk_slc_w >= 32'd1 &&
                   chk_sbl_w + chk_slc_w <= 32'(xf_q.img0.layers) &&
                   (xf_q.img0.itype == 2'd2 || (rg_q[10] == 32'h0 && rg_q[13] == 32'd1)) &&
                   rg_q[11] >= 32'd1 && rg_q[12] >= 32'd1 && rg_q[1] == 32'h0 &&
                   rg_q[8] + rg_q[11] <= 32'(chk_wm_w) && rg_q[9] + rg_q[12] <= 32'(chk_hm_w) &&
                   crl >= rg_q[11] && cih >= rg_q[12]);

    wire [18:0] xc_u_w  = f_uop(cprog_q, cpc_q);
    wire [31:0] xc_av_w = f_cop(xc_u_w[11:6]);
    wire [31:0] xc_bv_w = f_cop(xc_u_w[5:0]);
    wire [31:0] xc_dv_w = f_cdst(xc_u_w[15:12]);
    // Radix-2/Radix-4 exact partial-product select: under default MulRadixBits=2,
    // mb3_q = 3*mb_q shifts left by 2 alongside mb_q so each dibit select has
    // ZERO internal adders (43.10 -> <=25 FO4 R2R, and 100% exact across all 32 bits!).
    logic [63:0] mb3_q;
    logic [63:0] xc_pp_w;
    if (MulRadixBits == 2) begin : g_xc_rad2
      always_comb begin
        unique case (ma_q[1:0])
          2'd0:    xc_pp_w = 64'h0;
          2'd1:    xc_pp_w = mb_q;
          2'd2:    xc_pp_w = {mb_q[62:0], 1'b0};
          default: xc_pp_w = mb3_q;
        endcase
      end
    end else begin : g_xc_radn
      always_comb begin
        xc_pp_w = 64'h0;
        for (int b = 0; b < MulRadixBits; b++)
          if (ma_q[b]) xc_pp_w = xc_pp_w + (mb_q << b);
      end
    end
    wire [63:0] xc_mn_w   = mp_q + xc_pp_w;
    wire [32:0] xc_s33m_w = {1'b0, mdst_val_q} + {1'b0, mp_q[31:0]};
    wire [32:0] xc_s33a_w = {1'b0, xc_dv_q}    + {1'b0, xc_av_q};
    wire [31:0] xc_sub_w  = xc_dv_q - xc_av_q;

    wire [31:0] clr_lc_w = (rg_q[2] == 32'hFFFF_FFFF)
                           ? (rg_q[1] >= 32'(xf_q.img0.mips) ? 32'h0 : 32'(xf_q.img0.mips) - rg_q[1])
                           : rg_q[2];
    wire [31:0] clr_nl0_w = (rg_q[4] == 32'hFFFF_FFFF)
                            ? (xf_q.img0.itype == 2'd2 ? (rg_q[3] == 32'h0 ? 32'd1 : 32'h0)
                               : (rg_q[3] >= 32'(xf_q.img0.layers) ? 32'h0 : 32'(xf_q.img0.layers) - rg_q[3]))
                            : rg_q[4];
    wire [31:0] clr_nl_w = (xf_q.img0.itype == 2'd2 && rg_q[3] == 32'h0 && clr_nl0_w == 32'd1)
                           ? {20'h0, xf_q.img0.layers} : clr_nl0_w;

    wire [15:0] mip_wm2_w = f_mdim(cwl_iw, im_m_q);
    wire [31:0] mip_pt_w  = f_mpitch(cwl_iw, im_dst_q ? xf_q.img1.fmt : xf_q.img0.fmt, im_m_q);
    wire [4:0]  mip_nm_w  = im_dst_q ? xf_q.img1.mips : xf_q.img0.mips;

    wire [64:0] nxt_sn_w = (r_row_q + 32'd1 < r_rows_q) ? ({1'b0, so_q} + 65'(s_rstep_q))
                                                        : ({1'b0, so_q} + 65'(s_ladj_q));
    wire [64:0] nxt_dn_w = (r_row_q + 32'd1 < r_rows_q) ? ({1'b0, do_q} + 65'(d_rstep_q))
                                                        : ({1'b0, do_q} + 65'(d_ladj_q));
    wire [64:0] sb_dn_w  = {1'b0, sb_drow_q} + 65'(sb_dpit_q);
    wire [64:0] sb_sn_w  = sb_yy_q[0] ? ({1'b0, sb_srow_q} + 65'(sb_spit_q)) : {1'b0, sb_srow_q};

    wire [7:0]   cp_attr_w  = APU_VN_IMG_ATTR[xf_q.img0.fmt[5:0]];
    wire [7:0]   cp_bpp_w   = APU_VN_IMG_BPP[xf_q.img0.fmt[5:0]];
    wire [3:0]   cp_ncomp_w = 4'(cp_attr_w[2:0]) + 4'd1;
    wire [5:0]   cp_cbits_w = 6'({cp_bpp_w, 3'b0} >>
                              (cp_attr_w[2:0] == 3'd3 ? 6'd2 : cp_attr_w[2:0] == 3'd1 ? 6'd1 : 6'd0));
    wire [31:0]  cp_cw_w    = (clr_ci_q == 4'd0) ? rg_q[0] : clr_col_q[clr_ci_q[1:0]];
    wire         cp_alpha_w = (cp_ncomp_w == 4'd4) && (clr_ci_q == 4'd3);
    wire         cp_need_sr = cp_attr_w[7] && !cp_alpha_w && !cp_attr_w[3] && !cp_attr_w[4] && !sr_rdy_q;
    wire [127:0] cp_cv_w    = (cp_attr_w[3] || cp_attr_w[4]) ? (128'(cp_cw_w) & ((128'h1 << cp_cbits_w) - 128'h1))
                            : cp_attr_w[5] ? 128'(32'(f_f32_f16(cp_cw_w)))
                            : (cp_attr_w[7] && !cp_alpha_w) ? 128'(32'(sr_res_q))
                            : 128'(32'(f_f32_u8(cp_cw_w)));
    wire [3:0]   cp_cj_w    = (cp_attr_w[6] && clr_ci_q < 4'd3) ? (4'd2 - clr_ci_q) : clr_ci_q;
    wire [127:0] cp_tex_w   = ((clr_ci_q == 4'd0) ? 128'h0 : clr_pat_q) |
                              (cp_cv_w << ({2'h0, cp_cj_w, 3'b0} << cp_cbits_w[5:4]));

    wire [8:0]  sr_mid_w  = (sr_lo_q + sr_hi_q + 9'd1) >> 1;
    wire [15:0] sr_lv_w   = 16'(APU_SRGB_TO_LIN[sr_mid_w[7:0]]);
    wire [8:0]  sr_flo_w  = (sr_lv_w <= sr_lin_q) ? sr_mid_w : sr_lo_q;
    wire [15:0] sr_flut_w = (sr_lv_w <= sr_lin_q) ? sr_lv_w  : sr_lut_q;
    wire [15:0] sr_lup_w  = 16'(APU_SRGB_TO_LIN[sr_flo_w[7:0] + 8'd1]);

    // H-PT4: hoist all function evaluations out of always_ff (calls=0!)
    wire        start_dfmt_w = f_is_dfmt(xf_q.img0.fmt);
    wire [15:0] pay_vi2_w    = f_pay6(xf_q.pay_base, vi_q[15:0], 16'd2);
    wire [15:0] pay_vi4_w    = f_pay6(xf_q.pay_base, vi_q[15:0], 16'd4);
    wire [15:0] pay_vi6_w    = f_pay6(xf_q.pay_base, vi_q[15:0], 16'd6);
    wire [15:0] pay_vj4_w    = f_pay6(xf_q.pay_base, vj_q[15:0], 16'd4);
    wire [15:0] pay_vj6_w    = f_pay6(xf_q.pay_base, vj_q[15:0], 16'd6);
    wire [15:0] pay_ei2_w    = f_pay6(xf_q.pay_base, ei_q[15:0], 16'd2);
    wire [15:0] pay_ei4_w    = f_pay6(xf_q.pay_base, ei_q[15:0], 16'd4);
    wire [15:0] pay_ei6_w    = f_pay6(xf_q.pay_base, ei_q[15:0], 16'd6);
    wire [31:0] sb_spit_w    = f_mpitch(xf_q.img0.w, xf_q.img0.fmt, 5'd0);
    wire [31:0] sb_dpit_w    = f_mpitch(xf_q.img1.w, xf_q.img1.fmt, 5'd0);
    wire [127:0] dclr_pat_w  = f_rep16(
        (xf_q.img0.fmt == 8'(APU_IMG_FMT_D16_UNORM))
          ? 128'(f_f32_u16(xf_q.src_base))
          : 128'(xf_q.src_base), f_l2(cp_bpp_w));
    wire [127:0] cclr_pat_w  = f_rep16(cp_tex_w, f_l2(cp_bpp_w));
    wire [15:0]  sr_lin_w    = f_f32_l16(cp_cw_w);
    wire [3:0]   keep_ones_w = 4'($countones(rd_data.keep));
    wire [3:0]   run_step_w  = is_upd ? upd_n
                             : is_fill ? (crem_ge8_q ? 4'd8 : 4'd4)
                                       : (crem_ge8_q ? 4'd8 : {1'b0, crem_q[2:0]});
    wire [31:0]  crem_sub_w  = crem_q - {28'h0, run_step_w};
    wire [31:0]  next_csz_w  = (next_rem_q > 64'(ChunkMax)) ? 32'(ChunkMax) : next_rem_q[31:0];

    logic        cwb_en_w;
    logic [3:0]  cwb_dst_w;
    logic [31:0] cwb_val_w;
    always_comb begin
      cwb_en_w  = 1'b0;
      cwb_dst_w = mdst_q;
      cwb_val_w = xc_s33m_w[31:0];
      if (st_calc_w && !mrun_q && !c_fetch_q) begin
        if (mfin_q) begin
          cwb_en_w  = 1'b1;
          cwb_dst_w = mdst_q;
          cwb_val_w = xc_s33m_w[31:0];
        end else begin
          cwb_dst_w = xc_u_q[15:12];
          unique case (xc_u_q[18:16])
            COP_SET: begin cwb_en_w = 1'b1; cwb_val_w = xc_av_q; end
            COP_ADD: begin cwb_en_w = 1'b1; cwb_val_w = xc_s33a_w[31:0]; end
            COP_SUB: begin cwb_en_w = 1'b1; cwb_val_w = xc_sub_w; end
            default: ;
          endcase
        end
      end
    end

    // H-PT1: isolate 128-bit clr_pat_q into 4x32b slices (cuts 128-flop load!)
    wire clr_pat_dclr_en = st_clrp_w && is_dclr;
    wire clr_pat_zero_en = st_clrp_w && !is_dclr && (clr_ci_q == 4'd0) && cp_need_sr;
    wire clr_pat_done_en = st_clrp_w && !is_dclr && !cp_need_sr &&
                           ((clr_ci_q + 4'd1) >= cp_ncomp_w);
    wire clr_pat_step_en = st_clrp_w && !is_dclr && !cp_need_sr &&
                           ((clr_ci_q + 4'd1) < cp_ncomp_w);
    for (genvar gp = 0; gp < 4; gp++) begin : g_clr_pat
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) clr_pat_q[32*gp +: 32] <= '0;
        else if (clr_pat_dclr_en) clr_pat_q[32*gp +: 32] <= dclr_pat_w[32*gp +: 32];
        else if (clr_pat_zero_en) clr_pat_q[32*gp +: 32] <= '0;
        else if (clr_pat_done_en) clr_pat_q[32*gp +: 32] <= cclr_pat_w[32*gp +: 32];
        else if (clr_pat_step_en) clr_pat_q[32*gp +: 32] <= cp_tex_w[32*gp +: 32];
      end
    end

    // H-PT2: row-local MSAA resolve byte accumulators
    for (genvar gb = 0; gb < 8; gb++) begin : g_res_acc
      wire [2:0] boff3_w = 3'(gb) - rd_data.offset[2:0];
      wire       clr_en  = st_resrd_w && (res_s_q == 2'd0);
      wire       acc_en  = st_resrun_w && rd_dv && rd_dr && res_lane_ok_q[gb] &&
                           (~|rd_data.offset[31:3]) &&
                           ((gb == 7) ? 1'b1 : (3'(gb) >= rd_data.offset[2:0])) &&
                           rd_data.keep[boff3_w];
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) res_acc[gb] <= '0;
        else begin
          unique case ({clr_en, acc_en})
            2'b10:   res_acc[gb] <= '0;
            2'b01:   res_acc[gb] <= res_acc[gb] + {8'h0, rd_data.data[8 * boff3_w +: 8]};
            default: ;
          endcase
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        begin state_q <= XIdle; state_op_q <= XIdle; end
        xf_q       <= '0;
        fill_q     <= '0;
        begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
        pay_half_q <= 1'b0;
        pay_adr_q  <= '0;
        pay_ret_q  <= XIdle;
        pw_q       <= '0;
        hoff_q     <= '0;
        hsz_q      <= '0;
        vi_q       <= '0;
        vj_q       <= '0;
        ei_q       <= '0;
        so_q       <= '0;
        do_q       <= '0;
        sz_q       <= '0;
        os_q       <= '0;
        coff_q     <= '0;
        csz_q      <= '0;
        csent_q    <= '0;
        crem_q     <= '0;
        crem_nz_q  <= 1'b0;
        crem_ge8_q <= 1'b0;
        crem_le8_q <= 1'b0;
        next_rem_q <= '0;
        hdr_eff_q  <= '0;
        hdr_drem_q <= '0;
        hdr_bad_q  <= 1'b0;
        chk_vok_q  <= 1'b0;
        row_more_q <= 1'b0;
        reg_more_q <= 1'b0;
        clr_mrem_q <= '0;
        clr_lrem_q <= '0;
        is_copy_q  <= 1'b0; is_fill_q <= 1'b0; is_upd_q <= 1'b0; is_upd_op_q <= 1'b0;
        is_b2i_q   <= 1'b0; is_i2b_q  <= 1'b0; is_i2i_q <= 1'b0;
        is_clr_q   <= 1'b0; is_dclr_q <= 1'b0; is_img_q <= 1'b0;
        is_rd_q    <= 1'b0; is_blit_op_q <= 1'b0;
        reg_z_q    <= 1'b0; reg_1_q <= 1'b0; bpp_eq_q <= 1'b0; fmt_eq_q <= 1'b0;
        blit_bad_q <= 1'b0; cleari_bad_q <= 1'b0; img1_m1_q <= 1'b0;
        pw_nz_q    <= 1'b0; sz_nz_q <= 1'b0; ov_s_lt_d1_q <= 1'b0;
        flush_q    <= 1'b0; clr_r4_we_q <= 1'b0; ov_s1_q <= '0;
        clr_r4_val_q <= '0; res_lane_ok_q <= '0; rg8_m_q <= '0;
        copy_more_q <= 1'b0; img_more_q <= 1'b0; ei_last_q <= 1'b0; rem_nz_q <= 1'b0;
        rg2_all1_q <= 1'b0; rg4_all1_q <= 1'b0; rg3_z_q <= 1'b0; rg4_1_or_f_q <= 1'b0;
        im_last_m_q <= 1'b0; i2i_need_dst_q <= 1'b0; cmip_more_q <= 1'b0; xs_clr_more_q <= 1'b0;
        xs_i2i_more_q <= 1'b0; res_row_done_q <= 1'b0;
        coff_nxt_q <= '0; res_coff_nxt_q <= '0;
        c_fetch_q <= 1'b0; xc_u_q <= '0; xc_av_q <= '0; xc_bv_q <= '0;
        xc_dv_q <= '0; xc_dv_mac_q <= '0; mdst_val_q <= '0;
        sbl_q <= '0; slc_q <= '0; dbl_q <= '0; dlc_q <= '0;
        clr_mrem5_q <= '0; clr_lrem12_q <= '0;
        sr_lv_q <= '0; sr_flut_q <= '0; sr_mid_q <= '0; sr_mid_m1_q <= '0; sr_flo_q <= '0;
        rem_q      <= '0;
        rd_iss_q   <= 1'b0;
        wr_iss_q   <= 1'b0;
        rd_done_q  <= 1'b0;
        wr_done_q  <= 1'b0;
        begin xf_fault_q <= 1'b0; xf_fault_op_q <= 1'b0; end
        poison_q   <= 1'b0;
        begin up_ph_q <= 1'b0; up_ph_op_q <= 1'b0; end
        up_lo_q    <= '0;
        begin up_v_q <= 1'b0; up_v_op_q <= 1'b0; end
        up_frag_q  <= '0;
        res_avg_q  <= '0;
        fwr_q        <= '0;
        frd_q        <= '0;
        fn_q         <= '0;
        fifo_space_q <= 1'b1;
        rw_i_q       <= '0;
        rg_n_q       <= '0;
        blit_q       <= 1'b0;
        sblit_q      <= 1'b0;
        sb_have_q    <= 1'b0;
        sb_k_q       <= '0;
        sb_ntex_q    <= '0;
        res_q        <= 1'b0;
        res_s_q      <= '0;
        res_plane_q  <= '0;
        res_wrp_q    <= 1'b0;
        xs_q       <= '0;
        xs_plane_q <= '0;
        xs_s_plane_q <= '0;
        xs_d_plane_q <= '0;
        rg_ret_q   <= XIdle;
        ri_q       <= '0;
        im_acc_q   <= '0;
        im_off_q   <= '0;
        im_pitch_q <= '0;
        im_wm_q    <= '0;
        im_hm_q    <= '0;
        im_m_q     <= '0;
        im_tgt_q   <= '0;
        im_dst_q   <= 1'b0;
        dm_off_q   <= '0;
        dm_pitch_q <= '0;
        dm_wm_q    <= '0;
        dm_hm_q    <= '0;
        r_lay_q    <= '0;
        r_row_q    <= '0;
        r_rows_q   <= '0;
        r_lays_q   <= '0;
        r_sz_q     <= '0;
        c_mip_q    <= '0;
        clr_ci_q   <= '0;
        pass_b_q    <= 1'b0;
        chk_bad_q   <= 1'b0;
        chk_rlast_q <= 1'b0;
        ov_hit_q    <= 1'b0;
        ov_jlast_q  <= 1'b0;
        ov_ilast_q  <= 1'b0;
        ov_s0_q     <= '0;
        ov_d0_q     <= '0;
        ov_d1_q     <= '0;
        va_bad_q    <= 1'b0;
        va_srem_q   <= '0;
        va_drem_q   <= '0;
        seed_q     <= 1'b0;
        s_rstep_q  <= '0;
        s_ladj_q   <= '0;
        d_rstep_q  <= '0;
        d_ladj_q   <= '0;
        cprog_q    <= '0;
        cpc_q      <= '0;
        cret_q     <= XIdle;
        covf_q     <= 1'b0;
        acc_q      <= '0;
        t0_q       <= '0;
        t1_q       <= '0;
        mrun_q     <= 1'b0;
        mfin_q     <= 1'b0;
        ma_q       <= '0;
        mb_q       <= '0;
        mb3_q      <= '0;
        mp_q       <= '0;
        mk_q       <= '0;
        mop_q      <= '0;
        mdst_q     <= '0;
        sr_rdy_q   <= 1'b0;
        sr_lin_q   <= '0;
        sr_lo_q    <= '0;
        sr_hi_q    <= '0;
        sr_lut_q   <= '0;
        sr_k_q     <= '0;
        sr_res_q   <= '0;
      end else begin
        flush_q <= flush_i;
        // ---- fragment FIFO -------------------------------------------
        if (fifo_push) begin
          ff_q[fwr_q] <= push_frag;
          fwr_q <= fwr_q == FBits'(FifoDepth - 1) ? '0 : fwr_q + 1'b1;
        end
        if (fifo_pop)
          frd_q <= frd_q == FBits'(FifoDepth - 1) ? '0 : frd_q + 1'b1;
        if (fifo_push && !fifo_pop) begin
          fn_q         <= fn_q + 1'b1;
          fifo_space_q <= (fn_q != (FBits+1)'(FifoDepth - 1));
        end else if (fifo_pop && !fifo_push) begin
          fn_q         <= fn_q - 1'b1;
          fifo_space_q <= 1'b1;
        end

        // ---- DMA completions / fault tracking ------------------------
        if (rd_cpl_v) begin
          rd_done_q <= 1'b1;
          if (rd_cpl.status != APU_DMA_OK) begin
            begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
            poison_q   <= 1'b1;
          end
        end
        if (wr_cpl_v) begin
          wr_done_q <= 1'b1;
          if (wr_cpl.status != APU_DMA_OK) begin
            begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
            poison_q   <= 1'b1;
          end
        end
        if (rd_fault || wr_fault) begin
          begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
          poison_q   <= 1'b1;
        end

        if (cwb_en_w) begin
          unique case (cwb_dst_w)
            CD_ACC:   acc_q     <= cwb_val_w;
            CD_T0:    t0_q      <= cwb_val_w;
            CD_T1:    t1_q      <= cwb_val_w;
            CD_SO:    so_q      <= {32'h0, cwb_val_w};
            CD_DO:    do_q      <= {32'h0, cwb_val_w};
            CD_SRST:  s_rstep_q <= cwb_val_w;
            CD_SLAD:  s_ladj_q  <= cwb_val_w;
            CD_DRST:  d_rstep_q <= cwb_val_w;
            CD_DLAD:  d_ladj_q  <= cwb_val_w;
            CD_RSZ:   r_sz_q    <= cwb_val_w;
            CD_RROWS: r_rows_q  <= cwb_val_w;
            CD_RLAYS: r_lays_q  <= cwb_val_w;
            CD_IMACC: im_acc_q  <= cwb_val_w;
            default: ;
          endcase
        end

        unique case (state_q)
          XIdle: begin
            begin xf_fault_q <= 1'b0; xf_fault_op_q <= 1'b0; end
            blit_q     <= 1'b0;
            sblit_q    <= 1'b0;
            if (work_valid_i && work_ready_o) begin
              automatic logic cp_i = (xf_i.op == APU_XFER_OP_COPY);
              automatic logic fl_i = (xf_i.op == APU_XFER_OP_FILL);
              automatic logic up_i = (xf_i.op == APU_XFER_OP_UPDATE);
              automatic logic b2_i = (xf_i.op == APU_XFER_OP_B2I);
              automatic logic i2_i = (xf_i.op == APU_XFER_OP_I2B);
              automatic logic ii_i = (xf_i.op == APU_XFER_OP_I2I || xf_i.op == APU_XFER_OP_RESOLVE);
              automatic logic cl_i = (xf_i.op == APU_XFER_OP_CLEARI);
              xf_q         <= xf_i;
              fill_q       <= work_i.rec.imm[0];
              is_copy_q    <= cp_i;
              is_fill_q    <= fl_i;
              is_upd_q     <= up_i;
              is_upd_op_q  <= up_i;
              is_b2i_q     <= b2_i;
              is_i2b_q     <= i2_i;
              is_i2i_q     <= ii_i;
              is_clr_q     <= cl_i;
              is_dclr_q    <= cl_i && xf_i.dst_size[0];
              is_img_q     <= b2_i || i2_i || ii_i || cl_i;
              is_rd_q      <= cp_i || b2_i || i2_i || ii_i;
              is_blit_op_q <= (xf_i.op == APU_XFER_OP_BLIT);
              reg_z_q      <= (xf_i.regions == 16'h0);
              reg_1_q      <= (xf_i.regions == 16'd1);
              bpp_eq_q     <= (APU_VN_IMG_BPP[xf_i.img0.fmt[5:0]] ==
                               APU_VN_IMG_BPP[xf_i.img1.fmt[5:0]]);
              fmt_eq_q     <= (xf_i.img0.fmt == xf_i.img1.fmt);
              blit_bad_q   <= (xf_i.regions != 16'd1) || (xf_i.img0.fmt != xf_i.img1.fmt);
              cleari_bad_q <= (xf_i.dst_size[0] != f_is_dfmt(xf_i.img0.fmt)) ||
                              (xf_i.img0.fmt == 8'(APU_IMG_FMT_D24_UNORM_S8_UINT));
              img1_m1_q    <= (xf_i.img1.mips <= 5'd1);
              coff_q       <= '0;
              pay_half_q   <= 1'b0;
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              pass_b_q     <= 1'b0;
              seed_q       <= 1'b0;
              clr_ci_q     <= '0;
              c_mip_q      <= '0;
              xs_q         <= '0;
              xs_plane_q   <= '0;
              xs_s_plane_q <= '0;
              xs_d_plane_q <= '0;
              begin state_q <= XStart; state_op_q <= XStart; end
            end
          end

          XStart: begin
            res_q <= (xf_q.op == APU_XFER_OP_RESOLVE) &&
                     (xf_q.img0.samples != 2'd0) &&
                     (APU_VN_IMG_BPP[xf_q.img0.fmt[5:0]] <= 8'd8);
            if (poison_q) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else begin
              unique case (xf_q.op)
                APU_XFER_OP_COPY: begin
                  if (reg_z_q) begin
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else begin
                    vi_q      <= '0;
                    pay_adr_q <= xf_q.pay_base;
                    pay_ret_q <= XVaS;
                    begin state_q <= XPay; state_op_q <= XPay; end
                  end
                end
                APU_XFER_OP_B2I, APU_XFER_OP_I2B: begin
                  if (reg_z_q) begin
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else begin
                    pass_b_q  <= 1'b0;
                    ri_q      <= '0;
                    rw_i_q    <= '0;
                    rg_n_q    <= 5'd14;
                    pay_adr_q <= xf_q.pay_base;
                    rg_ret_q  <= XImgChk0;
                    begin state_q <= XImgRd; state_op_q <= XImgRd; end
                  end
                end
                APU_XFER_OP_I2I, APU_XFER_OP_RESOLVE: begin
                  if (reg_z_q) begin
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else if (!bpp_eq_q) begin
                    begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else begin
                    pass_b_q  <= 1'b0;
                    ri_q      <= '0;
                    rw_i_q    <= '0;
                    rg_n_q    <= 5'd17;
                    pay_adr_q <= xf_q.pay_base;
                    rg_ret_q  <= XImgChk0;
                    begin state_q <= XImgRd; state_op_q <= XImgRd; end
                  end
                end
                APU_XFER_OP_BLIT: begin
                  if (blit_bad_q) begin
                    begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else begin
                    blit_q    <= 1'b1;
                    pass_b_q  <= 1'b0;
                    ri_q      <= '0;
                    rw_i_q    <= '0;
                    rg_n_q    <= 5'd20;
                    pay_adr_q <= xf_q.pay_base;
                    rg_ret_q  <= XBlitCvt;
                    begin state_q <= XImgRd; state_op_q <= XImgRd; end
                  end
                end
                APU_XFER_OP_CLEARI: begin
                  if (reg_z_q) begin
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else if (cleari_bad_q) begin
                    begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else if (xf_q.dst_size[0]) begin
                    begin state_q <= XClrPat; state_op_q <= XClrPat; end
                  end else begin
                    rw_i_q    <= '0;
                    rg_n_q    <= 5'd4;
                    pay_adr_q <= xf_q.pay_base;
                    rg_ret_q  <= XClrPat;
                    begin state_q <= XImgRd; state_op_q <= XImgRd; end
                  end
                end
                default: begin
                  pay_adr_q <= xf_q.pay_base;
                  pay_ret_q <= XHdrA;
                  begin state_q <= XPay; state_op_q <= XPay; end
                end
              endcase
            end
          end

          // shared u64 arena fetch: two PAYREADs into pw_q
          XPay: begin
            if (!pay_fly_q) begin
              if (op_req_ready_i) begin
                begin pay_fly_q <= 1'b1; pay_fly_op_q <= 1'b1; end
                pay_adr_q <= pay_adr_q + 32'd1;
              end
            end else if (op_cpl_valid_i) begin
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              if (op_cpl_i.status != APU_OBJPAY_OK) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                begin state_q <= XDone; state_op_q <= XDone; end
              end else if (!pay_half_q) begin
                pw_q[31:0] <= op_cpl_i.rdata;
                pw_nz_q    <= (|op_cpl_i.rdata);
                pay_half_q <= 1'b1;
              end else begin
                pw_q[63:32] <= op_cpl_i.rdata;
                pw_nz_q     <= pw_nz_q || (|op_cpl_i.rdata);
                pay_half_q  <= 1'b0;
                begin state_q <= pay_ret_q; state_op_q <= pay_ret_q; end
              end
            end
            // a flush waits for an in-flight read to answer, then aborts
            if (flush_i && !(pay_fly_q && !op_cpl_valid_i)) begin
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              begin state_q <= XAbort; state_op_q <= XAbort; end
            end
          end

          // ---- FILL / UPDATE header {dstOffset, size} -----------------
          XHdrA: begin
            hoff_q    <= pw_q;
            pay_ret_q <= XHdrB;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XHdrB: begin
            hsz_q      <= pw_q;
            hdr_drem_q <= 64'(xf_q.dst_size) - hoff_q;
            hdr_bad_q  <= (hoff_q[1:0] != 2'b00) || (hoff_q > 64'(xf_q.dst_size));
            begin state_q <= XHdrPrep; state_op_q <= XHdrPrep; end
          end
          XHdrPrep: begin
            hdr_eff_q <= hdr_eff_w;
            hdr_bad_q <= hdr_bad_q ||
                         (is_upd && (hsz_q[1:0] != 2'b00 || hsz_q == 64'h0 || hsz_q > 64'd65536)) ||
                         (is_fill && hsz_q != WHOLE && hsz_q[1:0] != 2'b00);
            begin state_q <= XHdrChk; state_op_q <= XHdrChk; end
          end
          XHdrChk: begin
            if (hdr_bad_q || (hdr_eff_q > hdr_drem_q)) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (hdr_eff_q == 64'h0) begin
              begin state_q <= XDone; state_op_q <= XDone; end
            end else begin
              rem_q      <= hdr_eff_q;
              rem_nz_q   <= 1'b1;
              next_rem_q <= hdr_eff_q;
              if (is_upd) pay_adr_q <= xf_q.pay_base + 16'd4;
              rd_iss_q   <= 1'b0;
              rd_done_q  <= 1'b1;
              wr_iss_q   <= 1'b0;
              wr_done_q  <= 1'b0;
              coff_q     <= '0;
              fn_q         <= '0; fwr_q <= '0; frd_q <= '0; fifo_space_q <= 1'b1;
              begin up_ph_q <= 1'b0; up_ph_op_q <= 1'b0; end
              begin up_v_q <= 1'b0; up_v_op_q <= 1'b0; end
              begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
            end
          end

          // ---- COPY pass A: bounds + overlap ---------------------------
          XVaS: begin
            so_q      <= pw_q;
            pay_adr_q <= {16'h0, pay_vi2_w};
            pay_ret_q <= XVaD;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XVaD: begin
            do_q      <= pw_q;
            va_srem_q <= 64'(xf_q.src_size) - so_q;
            va_drem_q <= 64'(xf_q.dst_size) - pw_q;
            va_bad_q  <= (so_q > 64'(xf_q.src_size)) || (pw_q > 64'(xf_q.dst_size));
            pay_adr_q <= {16'h0, pay_vi4_w};
            pay_ret_q <= XVaChkP;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XVaChkP: begin
            sz_q       <= pw_q;
            sz_nz_q    <= pw_nz_q;
            va_bad_q   <= va_bad_q || (pw_q > va_srem_q) || (pw_q > va_drem_q);
            ov_ilast_q <= ((vi_q + 16'd1) >= xf_q.regions);
            begin state_q <= XVaChk; state_op_q <= XVaChk; end
          end
          XVaChk: begin
            if (va_bad_q) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (!sz_nz_q) begin
              if (ov_ilast_q) begin
                ei_q      <= '0;
                pay_adr_q <= xf_q.pay_base;
                pay_ret_q <= XExS;
                begin state_q <= XPay; state_op_q <= XPay; end
              end else begin
                vi_q      <= vi_q + 16'd1;
                pay_adr_q <= {16'h0, pay_vi6_w};
                pay_ret_q <= XVaS;
                begin state_q <= XPay; state_op_q <= XPay; end
              end
            end else begin
              vj_q      <= '0;
              ov_d0_q   <= 64'(xf_q.dst_base) + do_q;
              ov_d1_q   <= (64'(xf_q.dst_base) + do_q) + sz_q;
              pay_adr_q <= xf_q.pay_base;
              pay_ret_q <= XOvA;
              begin state_q <= XPay; state_op_q <= XPay; end
            end
          end
          XOvA: begin
            os_q          <= pw_q;
            ov_s0_q       <= 64'(xf_q.src_base) + pw_q;
            ov_s_lt_d1_q  <= ((64'(xf_q.src_base) + pw_q) < ov_d1_q);
            pay_adr_q     <= {16'h0, pay_vj4_w};
            pay_ret_q     <= XOvChkP0;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XOvChkP0: begin
            ov_s1_q    <= ov_s0_q + pw_q;
            ov_jlast_q <= ((vj_q + 16'd1) >= xf_q.regions);
            ov_ilast_q <= ((vi_q + 16'd1) >= xf_q.regions);
            begin state_q <= XOvChkP; state_op_q <= XOvChkP; end
          end
          XOvChkP: begin
            ov_hit_q <= pw_nz_q && ov_s_lt_d1_q && (ov_d0_q < ov_s1_q);
            begin state_q <= XOvChk; state_op_q <= XOvChk; end
          end
          XOvChk: begin
            if (ov_hit_q) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (ov_jlast_q) begin
              if (ov_ilast_q) begin
                ei_q      <= '0;
                pay_adr_q <= xf_q.pay_base;
                pay_ret_q <= XExS;
                begin state_q <= XPay; state_op_q <= XPay; end
              end else begin
                vi_q      <= vi_q + 16'd1;
                pay_adr_q <= {16'h0, pay_vi6_w};
                pay_ret_q <= XVaS;
                begin state_q <= XPay; state_op_q <= XPay; end
              end
            end else begin
              vj_q      <= vj_q + 16'd1;
              pay_adr_q <= {16'h0, pay_vj6_w};
              pay_ret_q <= XOvA;
              begin state_q <= XPay; state_op_q <= XPay; end
            end
          end

          // ---- COPY pass B: re-read region ei, then execute ------------
          XExS: begin
            so_q      <= pw_q;
            pay_adr_q <= {16'h0, pay_ei2_w};
            pay_ret_q <= XExD;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XExD: begin
            do_q      <= pw_q;
            ei_last_q <= ((ei_q + 16'd1) >= xf_q.regions);
            pay_adr_q <= {16'h0, pay_ei4_w};
            pay_ret_q <= XExChk;
            begin state_q <= XPay; state_op_q <= XPay; end
          end
          XExChk: begin
            sz_q <= pw_q;
            if (!pw_nz_q) begin
              if (ei_last_q) begin
                begin state_q <= XDone; state_op_q <= XDone; end
              end else begin
                ei_q      <= ei_q + 16'd1;
                pay_adr_q <= {16'h0, pay_ei6_w};
                pay_ret_q <= XExS;
                begin state_q <= XPay; state_op_q <= XPay; end
              end
            end else begin
              coff_q     <= '0;
              next_rem_q <= pw_q;
              rd_iss_q   <= 1'b0;
              wr_iss_q   <= 1'b0;
              rd_done_q  <= 1'b0;
              wr_done_q  <= 1'b0;
              fn_q       <= '0; fwr_q <= '0; frd_q <= '0; fifo_space_q <= 1'b1;
              begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
            end
          end

          XNextChunk: begin
            csz_q      <= next_csz_w;
            csent_q    <= '0;
            crem_q     <= next_csz_w;
            crem_nz_q  <= (|next_csz_w);
            crem_ge8_q <= (|next_csz_w[31:3]);
            crem_le8_q <= (~(|next_csz_w[31:4])) && (!next_csz_w[3] || (next_csz_w[2:0] == 3'd0));
            begin state_q <= res_q ? XResRow : XReq; state_op_q <= res_q ? XResRow : XReq; end
          end

          // ---- issue one chunk's DMA requests --------------------------
          XReq: begin
            coff_nxt_q  <= coff_q + {32'h0, csz_q};
            copy_more_q <= ((coff_q + {32'h0, csz_q}) < sz_q);
            img_more_q  <= ((coff_q + {32'h0, csz_q}) < {32'h0, r_sz_q});
            ei_last_q   <= ((ei_q + 16'd1) >= xf_q.regions);
            if (rd_req_v && rd_req_rdy) rd_iss_q <= 1'b1;
            if (wr_req_v && wr_req_rdy) wr_iss_q <= 1'b1;
            if ((!is_rd || rd_iss_q || (rd_req_v && rd_req_rdy)) &&
                (wr_iss_q || wr_req_rdy))
              begin state_q <= XRun; state_op_q <= XRun; end
          end

          XRun: begin
            // UPDATE word fetch handshakes
            if (upd_go && op_req_ready_i) begin
              begin pay_fly_q <= 1'b1; pay_fly_op_q <= 1'b1; end
              pay_adr_q <= pay_adr_q + 32'd1;
            end
            if (up_ph_q && !pay_fly_q && op_req_ready_i &&
                is_upd) begin
              begin pay_fly_q <= 1'b1; pay_fly_op_q <= 1'b1; end
              pay_adr_q <= pay_adr_q + 32'd1;
            end
            if (pay_fly_q && op_cpl_valid_i) begin
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              if (op_cpl_i.status != APU_OBJPAY_OK) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              end else if (discard) begin
                begin up_ph_q <= 1'b0; up_ph_op_q <= 1'b0; end
              end else if (!up_ph_q) begin
                up_lo_q <= op_cpl_i.rdata;
                if (upd_n == 4'd8) begin
                  begin up_ph_q <= 1'b1; up_ph_op_q <= 1'b1; end              // fetch the second word
                end else begin
                  begin up_v_q <= 1'b1; up_v_op_q <= 1'b1; end
                  up_frag_q.data   <= {32'h0, op_cpl_i.rdata};
                  up_frag_q.keep   <= 8'h0f;
                  up_frag_q.offset <= csent_q;
                  up_frag_q.last   <= crem_le8_q;
                end
              end else begin
                begin up_v_q <= 1'b1; up_v_op_q <= 1'b1; end
                up_frag_q.data   <= {op_cpl_i.rdata, up_lo_q};
                up_frag_q.keep   <= 8'hff;
                up_frag_q.offset <= csent_q;
                up_frag_q.last   <= crem_le8_q;
                begin up_ph_q <= 1'b0; up_ph_op_q <= 1'b0; end
              end
            end
            if ((up_v_q && fifo_space && !discard && is_upd) || fill_go || clr_go) begin
              if (up_v_q && fifo_space && !discard && is_upd) begin up_v_q <= 1'b0; up_v_op_q <= 1'b0; end
              if (!is_clr) begin
                rem_q    <= rem_q - {60'h0, run_step_w};
                rem_nz_q <= (rem_q != {60'h0, run_step_w});
              end
              csent_q    <= csent_q + {28'h0, run_step_w};
              crem_q     <= crem_sub_w;
              crem_nz_q  <= (|crem_sub_w);
              crem_ge8_q <= (|crem_sub_w[31:3]);
              crem_le8_q <= (~(|crem_sub_w[31:4])) && (!crem_sub_w[3] || (crem_sub_w[2:0] == 3'd0));
            end

            if (sblit_q && rd_dv && rd_dr && !discard) begin
              if ((rd_data.offset[1:0] != 2'b00) ||
                  (keep_ones_w[1:0] != 2'b00) ||
                  (keep_ones_w < 4'd4)) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              end else begin
                sb_frag_q <= rd_data;
                sb_ntex_q <= keep_ones_w[3:2];
                sb_k_q    <= '0;
                sb_have_q <= 1'b1;
              end
            end
            if (sblit_q && sb_go && !discard) begin
              // a dst fragment was pushed this cycle: consume the texel
              if (sb_k_q + 2'd1 >= sb_ntex_q)
                sb_have_q <= 1'b0;
              else
                sb_k_q    <= sb_k_q + 2'd1;
            end

            // chunk done when both legs completed and the FIFO drained;
            // on fault the halted leg never drains — stranded fragments
            // and a pending update word are discarded instead of blocking
            if (rd_settled && wr_settled && !fifo_push &&
                (!sblit_q || !sb_have_q) &&
                !(pay_fly_q && !op_cpl_valid_i) &&
                (fn_q == '0 || xf_fault_q) && (!up_v_q || xf_fault_q)) begin
              if (xf_fault_q) begin
                begin state_q <= XDone; state_op_q <= XDone; end
              end else if (sblit_q) begin
                begin state_q <= XSbNxt; state_op_q <= XSbNxt; end
              end else begin
                unique case ({is_copy, is_img})
                  2'b10: begin
                    if (copy_more_q) begin
                      coff_q     <= coff_nxt_q;
                      next_rem_q <= sz_q - coff_nxt_q;
                      rd_iss_q   <= 1'b0; wr_iss_q  <= 1'b0;
                      rd_done_q  <= 1'b0; wr_done_q <= 1'b0;
                      begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
                    end else if (ei_last_q) begin
                      begin state_q <= XDone; state_op_q <= XDone; end
                    end else begin
                      ei_q      <= ei_q + 16'd1;
                      pay_adr_q <= {16'h0, pay_ei6_w};
                      begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
                      pay_ret_q <= XExS;
                      begin state_q <= XPay; state_op_q <= XPay; end
                    end
                  end
                  2'b01: begin
                    if (img_more_q) begin
                      coff_q     <= coff_nxt_q;
                      next_rem_q <= {32'h0, r_sz_q} - coff_nxt_q;
                      rd_iss_q   <= 1'b0; wr_iss_q  <= 1'b0;
                      rd_done_q  <= 1'b0; wr_done_q <= 1'b0;
                      begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
                    end else begin
                      begin state_q <= XImgNxt; state_op_q <= XImgNxt; end
                    end
                  end
                  default: begin
                    if (rem_nz_q) begin
                      coff_q     <= coff_nxt_q;
                      next_rem_q <= rem_q;
                      wr_iss_q   <= 1'b0;
                      wr_done_q  <= 1'b0;
                      begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
                    end else begin
                      begin state_q <= XDone; state_op_q <= XDone; end
                    end
                  end
                endcase
              end
            end
            if (flush_i) begin state_q <= XAbort; state_op_q <= XAbort; end
          end

          // ---- §12.3 C/5b: image-class records -----------------------
          // stream rg_n words at pay_adr_q into rg_q, then rg_ret_q;
          // pay_adr advances past the region so sequential sweeps keep
          // walking the record
          XImgRd: begin
            if (!pay_fly_q && op_req_ready_i) begin pay_fly_q <= 1'b1; pay_fly_op_q <= 1'b1; end
            if (pay_fly_q && op_cpl_valid_i) begin
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              if (op_cpl_i.status != APU_OBJPAY_OK) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                begin state_q <= XDone; state_op_q <= XDone; end
              end else begin
                rg_q[rw_i_q] <= op_cpl_i.rdata;
                pay_adr_q    <= pay_adr_q + 16'd1;
                if (rw_i_q + 5'd1 >= rg_n_q) begin state_q <= rg_ret_q; state_op_q <= rg_ret_q; end
                else                         rw_i_q <= rw_i_q + 5'd1;
              end
            end
            if (flush_i && !(pay_fly_q && !op_cpl_valid_i)) begin
              begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
              begin state_q <= XAbort; state_op_q <= XAbort; end
            end
          end

          // T1: rewrite one VkImageBlit region {srcSub 0..3, srcOffsets
          // 4..9, dstSub 10..13, dstOffsets 14..19} into the I2I layout
          // {srcSub 0..3, srcOffset 4..6, dstSub 7..10, dstOffset 11..13,
          // extent 14..16}.  Only an unscaled, unflipped region is a copy
          // (filter irrelevant); scaled/flipped/empty is refused unwritten.
          XBlitCvt: begin
            if (bl_sok_w) begin
              if (!pass_b_q) begin
                pass_b_q  <= 1'b1;
                ri_q      <= '0;
                rw_i_q    <= '0;
                c_mip_q   <= '0;
                pay_adr_q <= xf_q.pay_base;
                rg_ret_q  <= XBlitCvt;
                begin state_q <= XImgRd; state_op_q <= XImgRd; end
              end else begin
                sblit_q       <= 1'b1;
                sb_srclen_q   <= {bl_ex_w[29:0],  2'b0};
                sb_dstlen_q   <= {bl_dex_w[29:0], 2'b0};
                sb_last_off_q <= {bl_dex_w[29:0], 2'b0} - 32'd8;
                sb_drows_q  <= bl_dey_w;
                sb_spit_q   <= sb_spit_w;
                sb_dpit_q   <= sb_dpit_w;
                sb_srow_q   <= '0;
                sb_drow_q   <= '0;
                sb_yy_q     <= '0;
                sb_have_q   <= 1'b0;
                sb_k_q      <= '0;
                sb_ntex_q   <= '0;
                xf_q.op     <= APU_XFER_OP_I2I;
                is_i2i_q    <= 1'b1;
                is_img_q    <= 1'b1;
                is_rd_q     <= 1'b1;
                is_blit_op_q<= 1'b0;
                begin state_q <= XSbRow; state_op_q <= XSbRow; end
              end
            end else if ($signed(rg_q[7]) <= $signed(rg_q[4]) ||
                $signed(rg_q[8]) <= $signed(rg_q[5]) ||
                $signed(rg_q[9]) <= $signed(rg_q[6]) ||
                bl_dex_w != bl_ex_w || bl_dey_w != bl_ey_w || bl_dez_w != bl_ez_w) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else begin
              rg_q[7]  <= rg_q[10]; rg_q[8]  <= rg_q[11];
              rg_q[9]  <= rg_q[12]; rg_q[10] <= rg_q[13];
              rg_q[11] <= rg_q[14]; rg_q[12] <= rg_q[15];
              rg_q[13] <= rg_q[16];
              rg_q[14] <= bl_ex_w; rg_q[15] <= bl_ey_w; rg_q[16] <= bl_ez_w;
              xf_q.op      <= APU_XFER_OP_I2I;
              is_i2i_q     <= 1'b1;
              is_img_q     <= 1'b1;
              is_rd_q      <= 1'b1;
              is_blit_op_q <= 1'b0;
              begin state_q <= pass_b_q ? XImgGo : XImgChk0; state_op_q <= pass_b_q ? XImgGo : XImgChk0; end
            end
          end
          XImgChk0: begin
            automatic logic [11:0] lrem12_w =
                ((|rg_q[3][31:12]) || (rg_q[3][11:0] >= xf_q.img0.layers))
                  ? 12'h0 : (xf_q.img0.layers - rg_q[3][11:0]);
            automatic logic r3z_w   = (rg_q[3] == 32'h0);
            automatic logic r4f_w   = (&rg_q[4]);
            automatic logic r4_1f_w = (rg_q[4] == 32'd1) || r4f_w;
            chk_vok_q    <= chk_vok_w;
            sbl_q        <= chk_sbl_w;
            slc_q        <= chk_slc_w;
            dbl_q        <= chk_dbl_w;
            dlc_q        <= chk_dlc_w;
            clr_mrem5_q  <= ((|rg_q[1][31:5]) || (rg_q[1][4:0] >= xf_q.img0.mips))
                            ? 5'h0 : (xf_q.img0.mips - rg_q[1][4:0]);
            rg2_all1_q   <= (&rg_q[2]);
            clr_r4_we_q  <= ((xf_q.img0.itype == 2'd2) && r3z_w && r4_1f_w) || r4f_w;
            clr_r4_val_q <= ((xf_q.img0.itype == 2'd2) && r3z_w && r4_1f_w)
                            ? {1'b0, xf_q.img0.layers}
                            : (xf_q.img0.itype == 2'd2) ? {12'h0, r3z_w}
                                                        : {1'b0, lrem12_w};
            begin state_q <= XImgChk; state_op_q <= XImgChk; end
          end
          XImgChk: begin
            unique case ({is_i2i, (is_b2i || is_i2b), is_clr})
              3'b100: begin
                if (xf_q.img0.itype == 2'd2) begin
                  rg_q[2] <= sbl_q;
                  rg_q[3] <= slc_q;
                end
                if (xf_q.img1.itype == 2'd2) begin
                  rg_q[9]  <= dbl_q;
                  rg_q[10] <= dlc_q;
                end
              end
              3'b010: begin
                if (xf_q.img0.itype == 2'd2) begin
                  rg_q[6] <= sbl_q;
                  rg_q[7] <= slc_q;
                end
              end
              3'b001: begin
                if (rg2_all1_q)
                  rg_q[2] <= {27'h0, clr_mrem5_q};
                if (clr_r4_we_q)
                  rg_q[4] <= {19'h0, clr_r4_val_q};
              end
              default: ;
            endcase
            if (!chk_vok_q) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (is_b2i || is_i2b) begin
              cprog_q   <= CP_NEED;
              cpc_q     <= '0;
              covf_q    <= 1'b0;
              mrun_q    <= 1'b0;
              c_fetch_q <= 1'b1;
              cret_q    <= XImgChkP;
              begin state_q <= XCalc; state_op_q <= XCalc; end
            end else begin
              begin state_q <= XImgChkP; state_op_q <= XImgChkP; end
            end
          end

          // 2-stage region operand-bound check (splits 43.10 FO4 -> <34.00 FO4!)
          XImgChkP: begin
            chk_bad_q   <= (is_b2i || is_i2b) &&
                           (acc_q > (is_b2i ? xf_q.src_size : xf_q.dst_size));
            chk_rlast_q <= ((ri_q + 16'd1) >= xf_q.regions);
            begin state_q <= XImgChkN; state_op_q <= XImgChkN; end
          end
          XImgChkN: begin
            if (chk_bad_q) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (chk_rlast_q) begin
              // all regions clean: pass B re-reads region 0
              pass_b_q  <= 1'b1;
              ri_q      <= '0;
              rw_i_q    <= '0;
              c_mip_q   <= '0;
              pay_adr_q <= (is_clr && !is_dclr)
                           ? xf_q.pay_base + 16'd4 : xf_q.pay_base;
              rg_ret_q  <= is_clr ? XClrMip : blit_q ? XBlitCvt : XImgGo;
              begin state_q <= XImgRd; state_op_q <= XImgRd; end
            end else begin
              ri_q   <= ri_q + 16'd1;
              rw_i_q <= '0;
              begin state_q <= XImgRd; state_op_q <= XImgRd; end
            end
          end

          // shared-multiplier micro-step: SET/ADD/SUB retire in one
          // cycle, multiply-class steps take MulSteps radix cycles.
          // A >32-bit product or sum latches covf_q; the program's END
          // step turns it into the record's validation fault.
          XCalc: begin
            if (c_fetch_q) begin
              xc_u_q      <= xc_u_w;
              xc_av_q     <= xc_av_w;
              xc_bv_q     <= xc_bv_w;
              xc_dv_q     <= xc_dv_w;
              xc_dv_mac_q <= (xc_u_w[18:16] == COP_MUL || xc_u_w[18:16] == COP_MULNF)
                             ? 32'h0 : xc_dv_w;
              c_fetch_q   <= 1'b0;
            end else if (mrun_q) begin
              mp_q  <= xc_mn_w;
              ma_q  <= ma_q >> MulRadixBits;
              mb_q  <= mb_q << MulRadixBits;
              mb3_q <= mb3_q << MulRadixBits;
              if (mk_q == 6'(MulSteps - 1)) begin
                mrun_q <= 1'b0;
                mfin_q <= 1'b1;
              end else begin
                mk_q <= mk_q + 6'd1;
              end
            end else if (mfin_q) begin
              mfin_q    <= 1'b0;
              cpc_q     <= cpc_q + 6'd1;
              c_fetch_q <= 1'b1;
              if (mop_q == COP_MUL) begin
                if (mp_q[63:32] != 32'h0) covf_q <= 1'b1;
              end else if (mop_q != COP_MULNF) begin
                if (mp_q[63:32] != 32'h0 || xc_s33m_w[32])
                  covf_q <= 1'b1;
              end
            end else if (xc_u_q[18:16] == COP_END) begin
              if (covf_q) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                begin state_q <= XDone; state_op_q <= XDone; end
              end else begin
                begin state_q <= cret_q; state_op_q <= cret_q; end
              end
            end else if (xc_u_q[18:16] == COP_SET) begin
              cpc_q     <= cpc_q + 6'd1;
              c_fetch_q <= 1'b1;
            end else if (xc_u_q[18:16] == COP_ADD) begin
              if (xc_s33a_w[32]) covf_q <= 1'b1;
              cpc_q     <= cpc_q + 6'd1;
              c_fetch_q <= 1'b1;
            end else if (xc_u_q[18:16] == COP_SUB) begin
              if (xc_av_q > xc_dv_q) covf_q <= 1'b1;
              cpc_q     <= cpc_q + 6'd1;
              c_fetch_q <= 1'b1;
            end else begin
              ma_q       <= xc_av_q;
              mb_q       <= {32'h0, xc_bv_q};
              mb3_q      <= {31'h0, xc_bv_q, 1'b0} + {32'h0, xc_bv_q};
              mp_q       <= '0;
              mk_q       <= '0;
              mop_q      <= xc_u_q[18:16];
              mdst_q     <= xc_u_q[15:12];
              mdst_val_q <= xc_dv_mac_q;
              mrun_q     <= 1'b1;
            end
          end

          // pass B region entry: start the mip-offset walk.
          // The payload re-read restored the Vulkan layerCount, which
          // is 1 for a 3D image.  Depth lives in off.z/extent.depth.
          // Splice that onto the layer span again; the seed program
          // runs after the mip walk, so the update is visible there.
          XImgGo: begin
            if (is_b2i || is_i2b) begin
              if (xf_q.img0.itype == 2'd2) begin
                rg_q[6] <= rg_q[10];
                rg_q[7] <= rg_q[13];
              end
            end else if (is_i2i) begin
              if (xf_q.img0.itype == 2'd2) begin
                rg_q[2] <= rg_q[6];
                rg_q[3] <= rg_q[16];
              end
              if (xf_q.img1.itype == 2'd2) begin
                rg_q[9]  <= rg_q[13];
                rg_q[10] <= rg_q[16];
              end
            end
            im_m_q         <= '0;
            im_last_m_q    <= (xf_q.img0.mips <= 5'd1);
            i2i_need_dst_q <= is_i2i_q;
            im_acc_q       <= '0;
            im_dst_q       <= 1'b0;
            seed_q         <= 1'b1;
            im_tgt_q       <= is_i2i ? 5'(rg_q[1][4:0]) : 5'(rg_q[5][4:0]);
            rg8_m_q        <= rg_q[8][4:0];
            begin state_q <= XImgMip; state_op_q <= XImgMip; end
          end

          XClrMip: begin
            rg_q[2]        <= clr_lc_w;
            rg_q[4]        <= clr_nl_w;
            im_m_q         <= '0;
            im_last_m_q    <= (xf_q.img0.mips <= 5'd1);
            i2i_need_dst_q <= 1'b0;
            im_acc_q       <= '0;
            im_dst_q       <= 1'b0;
            seed_q         <= 1'b1;
            im_tgt_q       <= 5'(rg_q[1][4:0]) + {1'b0, c_mip_q};
            begin state_q <= XImgMip; state_op_q <= XImgMip; end
          end

          XImgMip: begin
            if (im_m_q == im_tgt_q) begin
              if (im_dst_q) begin
                dm_off_q   <= im_acc_q;
                dm_pitch_q <= mip_pt_w;
                dm_wm_q    <= mip_wm2_w;
                dm_hm_q    <= cwl_hm;
              end else begin
                im_off_q   <= im_acc_q;
                im_pitch_q <= mip_pt_w;
                im_wm_q    <= mip_wm2_w;
                im_hm_q    <= cwl_hm;
              end
            end
            if (im_last_m_q) begin
              if (i2i_need_dst_q) begin
                i2i_need_dst_q <= 1'b0;
                im_dst_q       <= 1'b1;
                im_m_q         <= '0;
                im_last_m_q    <= img1_m1_q;
                im_acc_q       <= '0;
                im_tgt_q       <= rg8_m_q;
              end else begin
                begin state_q <= XImgNxt; state_op_q <= XImgNxt; end
              end
            end else begin
              cprog_q   <= CP_MIP;
              cpc_q     <= '0;
              covf_q    <= 1'b0;
              mrun_q    <= 1'b0;
              c_fetch_q <= 1'b1;
              cret_q    <= XImgMip2;
              begin state_q <= XCalc; state_op_q <= XCalc; end
            end
          end

          XImgMip2: begin
            im_m_q      <= im_m_q + 5'd1;
            im_last_m_q <= ((im_m_q + 5'd2) >= mip_nm_w);
            begin state_q <= XImgMip; state_op_q <= XImgMip; end
          end

          XSeedR: begin
            next_rem_q <= {32'h0, r_sz_q};
            begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
          end

          XImgNxt: begin
            row_more_q    <= ((r_row_q + 32'd1) < r_rows_q);
            reg_more_q    <= ((ri_q + 16'd1) < xf_q.regions);
            cmip_more_q   <= ({28'h0, c_mip_q} + 32'd1 < rg_q[2]);
            xs_clr_more_q <= clr_msaa && ({30'h0, xs_q} + 32'd1 < clr_n_w);
            xs_i2i_more_q <= i2i_msaa && ({30'h0, xs_q} + 32'd1 < i2i_ns_w);
            if (seed_q) begin
              seed_q    <= 1'b0;
              r_row_q   <= '0;
              r_lay_q   <= '0;
              coff_q    <= '0;
              csent_q   <= '0;
              rd_iss_q  <= 1'b0; rd_done_q <= 1'b0;
              wr_iss_q  <= 1'b0; wr_done_q <= 1'b0;
              fn_q      <= '0; fwr_q <= '0; frd_q <= '0; fifo_space_q <= 1'b1;
              cprog_q   <= is_clr ? CP_CLR :
                           is_i2i ? CP_I2I :
                           is_b2i ? CP_B2I : CP_I2B;
              cpc_q     <= '0;
              covf_q    <= 1'b0;
              mrun_q    <= 1'b0;
              c_fetch_q <= 1'b1;
              cret_q    <= XSeedR;
              begin state_q <= XCalc; state_op_q <= XCalc; end
            end else begin
              begin state_q <= XImgNxt2; state_op_q <= XImgNxt2; end
            end
          end

          XImgNxt2: begin
            if (row_more_q || ((r_lay_q + 32'd1) < r_lays_q)) begin
              if (row_more_q) begin
                r_row_q <= r_row_q + 32'd1;
              end else begin
                r_row_q <= '0;
                r_lay_q <= r_lay_q + 32'd1;
              end
              if (nxt_sn_w[64:32] != 33'h0 || nxt_dn_w[64:32] != 33'h0) begin
                begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
                begin state_q <= XDone; state_op_q <= XDone; end
              end else begin
                so_q       <= nxt_sn_w[63:0];
                do_q       <= nxt_dn_w[63:0];
                coff_q     <= '0;
                rd_iss_q   <= 1'b0; rd_done_q <= 1'b0;
                wr_iss_q   <= 1'b0; wr_done_q <= 1'b0;
                next_rem_q <= {32'h0, r_sz_q};
                begin state_q <= XNextChunk; state_op_q <= XNextChunk; end
              end
            end else begin
              if (is_clr) begin
                if (xs_clr_more_q) begin
                  xs_q       <= xs_q + 2'd1;
                  xs_plane_q <= xs_plane_q + 64'(clr_plane_bytes_w);
                  begin state_q <= XClrMip; state_op_q <= XClrMip; end
                end else begin
                  xs_q       <= '0;
                  xs_plane_q <= '0;
                  if (cmip_more_q) begin
                    c_mip_q <= c_mip_q + 4'd1;
                    begin state_q <= XClrMip; state_op_q <= XClrMip; end
                  end else if (!reg_more_q) begin
                    begin state_q <= XDone; state_op_q <= XDone; end
                  end else begin
                    ri_q     <= ri_q + 16'd1;
                    c_mip_q  <= '0;
                    rw_i_q   <= '0;
                    rg_ret_q <= XClrMip;
                    begin state_q <= XImgRd; state_op_q <= XImgRd; end
                  end
                end
              end else if (xs_i2i_more_q) begin
                xs_q         <= xs_q + 2'd1;
                xs_s_plane_q <= xs_s_plane_q + 64'(i2i_s_plane_w);
                xs_d_plane_q <= xs_d_plane_q + 64'(i2i_d_plane_w);
                begin state_q <= XImgGo; state_op_q <= XImgGo; end
              end else begin
                xs_q         <= '0;
                xs_plane_q   <= '0;
                xs_s_plane_q <= '0;
                xs_d_plane_q <= '0;
                if (!reg_more_q) begin
                  begin state_q <= XDone; state_op_q <= XDone; end
                end else begin
                  ri_q     <= ri_q + 16'd1;
                  rw_i_q   <= '0;
                  rg_ret_q <= XImgGo;
                  begin state_q <= XImgRd; state_op_q <= XImgRd; end
                end
              end
            end
          end

          // ---- scaled NEAREST blit (exact-2x, bpp==4, zero offsets) ----
          // arm one dst row: re-read src row (yy>>1) and expand each src
          // texel into a {texel,texel} dst fragment.  Row bases are
          // image-internal offsets (the DMA map adds img{i}.base).
          XSbRow: begin
            so_q      <= {32'h0, sb_srow_q};
            do_q      <= {32'h0, sb_drow_q};
            coff_q    <= '0;
            csz_q     <= sb_dstlen_q;
            csent_q   <= '0;
            rd_iss_q  <= 1'b0; rd_done_q <= 1'b0;
            wr_iss_q  <= 1'b0; wr_done_q <= 1'b0;
            fn_q      <= '0; fwr_q <= '0; frd_q <= '0;
            sb_have_q <= 1'b0;
            sb_k_q    <= '0;
            sb_ntex_q <= '0;
            begin state_q <= XReq; state_op_q <= XReq; end
          end

          // dst row done: advance the dst row every row and the src row
          // every second dst row (src_row = yy>>1 changes after an odd
          // yy).  A >u32 row address faults rather than wrapping.
          XSbNxt: begin
            if (sb_yy_q + 32'd1 >= sb_drows_q) begin
              begin state_q <= XDone; state_op_q <= XDone; end
            end else if (sb_dn_w[64:32] != 33'h0 || sb_sn_w[64:32] != 33'h0) begin
              begin xf_fault_q <= 1'b1; xf_fault_op_q <= 1'b1; end
              begin state_q <= XDone; state_op_q <= XDone; end
            end else begin
              sb_drow_q <= sb_dn_w[31:0];
              if (sb_yy_q[0]) sb_srow_q <= sb_sn_w[31:0];
              sb_yy_q   <= sb_yy_q + 32'd1;
              begin state_q <= XSbRow; state_op_q <= XSbRow; end
            end
          end

          XClrPat: begin
            if (is_dclr) begin
              ri_q      <= '0;
              rw_i_q    <= '0;
              c_mip_q   <= '0;
              pass_b_q  <= 1'b0;
              rg_n_q    <= 5'd5;
              pay_adr_q <= xf_q.pay_base;
              rg_ret_q  <= XImgChk0;
              begin state_q <= XImgRd; state_op_q <= XImgRd; end
            end else begin
              if (clr_ci_q == 4'd0) begin
                clr_col_q[0] <= rg_q[0];
                clr_col_q[1] <= rg_q[1];
                clr_col_q[2] <= rg_q[2];
                clr_col_q[3] <= rg_q[3];
                sr_rdy_q     <= 1'b0;
              end
              if (cp_need_sr) begin
                sr_lin_q <= sr_lin_w;
                sr_lo_q  <= '0;
                sr_hi_q  <= 9'd255;
                sr_lut_q <= 16'(APU_SRGB_TO_LIN[0]);
                sr_k_q   <= '0;
                begin state_q <= XSrEnc; state_op_q <= XSrEnc; end
              end else begin
                sr_rdy_q <= 1'b0;
                if (clr_ci_q + 4'd1 >= cp_ncomp_w) begin
                  ri_q      <= '0;
                  rw_i_q    <= '0;
                  c_mip_q   <= '0;
                  pass_b_q  <= 1'b0;
                  rg_n_q    <= 5'd5;
                  pay_adr_q <= xf_q.pay_base + 16'd4;
                  rg_ret_q  <= XImgChk0;
                  begin state_q <= XImgRd; state_op_q <= XImgRd; end
                end else begin
                  clr_ci_q  <= clr_ci_q + 4'd1;
                end
              end
            end
          end

          XSrEnc: begin
            sr_mid_q    <= sr_mid_w;
            sr_mid_m1_q <= sr_mid_w - 9'd1;
            sr_lv_q     <= sr_lv_w;
            begin state_q <= XSrStep; state_op_q <= XSrStep; end
          end

          XSrStep: begin
            automatic logic sr_le_w = (sr_lv_q <= sr_lin_q);
            if (sr_k_q == 3'd7) begin
              sr_flo_q    <= sr_le_w ? sr_mid_q : sr_lo_q;
              sr_flut_q   <= sr_le_w ? sr_lv_q  : sr_lut_q;
              begin state_q <= XSrFin; state_op_q <= XSrFin; end
            end else begin
              sr_k_q <= sr_k_q + 3'd1;
              if (sr_le_w) begin
                sr_lo_q  <= sr_mid_q;
                sr_lut_q <= sr_lv_q;
              end else begin
                sr_hi_q <= sr_mid_m1_q;
              end
              begin state_q <= XSrEnc; state_op_q <= XSrEnc; end
            end
          end

          XSrFin: begin
            automatic logic [15:0] lup_w = 16'(APU_SRGB_TO_LIN[sr_flo_q[7:0] + 8'd1]);
            if (sr_flo_q == 9'd255 ||
                (17'(lup_w) - 17'(sr_lin_q) > 17'(sr_lin_q) - 17'(sr_flut_q)))
              sr_res_q <= 8'(sr_flo_q);
            else
              sr_res_q <= 8'(sr_flo_q + 9'd1);
            sr_rdy_q <= 1'b1;
            begin state_q <= XClrPat; state_op_q <= XClrPat; end
          end

          // ---- MSAA resolve averaging ----------------------------------
          // so_q/do_q hold the current dst row's plane-0 src base and dst
          // base (set by the shared I2I row walk); coff_q is the texel byte
          // cursor within the row.  Each texel gathers res_n_w sample-plane
          // reads res_plane_bytes_w apart, sums per byte into res_acc, then
          // writes the (sum+N/2)>>log2(N) average back through the FIFO.
          XResRow: begin
            coff_q      <= '0;
            res_s_q     <= '0;
            res_plane_q <= '0;
            res_wrp_q   <= 1'b0;
            csz_q       <= res_bpp_w;
            for (int b = 0; b < 8; b++)
              res_lane_ok_q[b] <= (4'(b) < res_bpp_w[3:0]);
            rd_iss_q    <= 1'b0; rd_done_q <= 1'b0;
            wr_iss_q    <= 1'b0; wr_done_q <= 1'b0;
            begin state_q <= XResRd; state_op_q <= XResRd; end
          end

          // issue the read for (texel=coff_q, sample=res_s_q) at
          // so_q + coff_q + res_plane_q, res_bpp_w bytes.  Sample 0 of a
          // texel clears the per-byte accumulators first.
          XResRd: begin
            if (rd_req_v && rd_req_rdy) rd_iss_q <= 1'b1;
            if (rd_iss_q) begin state_q <= XResRun; state_op_q <= XResRun; end
          end

          XResRun: begin
            if (rd_done_q) begin
              if ({30'h0, res_s_q} + 32'd1 >= res_n_w) begin
                res_avg_q <= res_avg_w;
                begin state_q <= XResWr; state_op_q <= XResWr; end
              end else begin
                res_s_q     <= res_s_q + 2'd1;
                res_plane_q <= res_plane_q + 64'(res_plane_bytes_w);
                rd_iss_q    <= 1'b0; rd_done_q <= 1'b0;
                begin state_q <= XResRd; state_op_q <= XResRd; end
              end
            end
          end

          XResWr: begin
            res_coff_nxt_q <= coff_q + {32'h0, res_bpp_w};
            res_row_done_q <= ((coff_q + {32'h0, res_bpp_w}) >= {32'h0, r_sz_q});
            if (!res_wrp_q && fifo_space) res_wrp_q <= 1'b1;
            if (wr_req_v && wr_req_rdy) wr_iss_q <= 1'b1;
            if (wr_iss_q && res_wrp_q) begin state_q <= XResWrD; state_op_q <= XResWrD; end
          end

          XResWrD: begin
            if (wr_done_q) begin
              coff_q      <= res_coff_nxt_q;
              res_s_q     <= '0;
              res_plane_q <= '0;
              res_wrp_q   <= 1'b0;
              rd_iss_q    <= 1'b0; rd_done_q <= 1'b0;
              wr_iss_q    <= 1'b0; wr_done_q <= 1'b0;
              if (res_row_done_q)
                begin state_q <= XImgNxt; state_op_q <= XImgNxt; end
              else
                begin state_q <= XResRd; state_op_q <= XResRd; end
            end
          end

          // done pulse; cmdexec sees work_done_i for one cycle
          XDone: begin state_q <= XIdle; state_op_q <= XIdle; end

          // engine reset: cancel both legs, drain to idle or halt
          XAbort: begin
            fn_q      <= '0; fwr_q <= '0; frd_q <= '0; fifo_space_q <= 1'b1;
            begin up_ph_q <= 1'b0; up_ph_op_q <= 1'b0; end begin up_v_q <= 1'b0; up_v_op_q <= 1'b0; end
            begin pay_fly_q <= 1'b0; pay_fly_op_q <= 1'b0; end
            if ((rd_idle || rd_fault) && (wr_idle || wr_fault) &&
                !rd_cpl_v && !wr_cpl_v)
              begin state_q <= XIdle; state_op_q <= XIdle; end
          end

          default: begin state_q <= XIdle; state_op_q <= XIdle; end
        endcase

        if (flush_i && !st_nofl_w)
          begin state_q <= XAbort; state_op_q <= XAbort; end

        if (xf_fault_q && st_res_w)
          begin state_q <= XDone; state_op_q <= XDone; end
      end
    end

    assign work_ready_o = st_idle_w && !flush_i;

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      op_req_valid_o && !op_req_ready_i |=>
        op_req_valid_o && $stable(op_req_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      rd_req_v && !rd_req_rdy |=> rd_req_v && $stable(rd_req));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      wr_req_v && !wr_req_rdy |=> wr_req_v && $stable(wr_req));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      fifo_push |-> fn_q < (FBits+1)'(FifoDepth));
    `endif

    // FP0 frame counters: xfer read/write leg occupancy + setup cost,
    // read hierarchically by benches (no port; PerfClassEn=0 -> no cells).
    // The legs overlap during XRun streaming, so a cycle can count in
    // BOTH rd and wr — this is leg OCCUPANCY, not a partition.  setup =
    // FSM busy with both legs idle (bounds/overlap/calc/mip/blit work).
    if (PerfClassEn) begin : gen_leg
      logic [2:0][31:0] leg_q;   // {setup, wr, rd}
      logic [31:0]      busy_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          leg_q  <= '0;
          busy_q <= '0;
        end else begin
          if (state_q != XIdle) busy_q <= busy_q + 32'd1;
          if (!rd_idle) leg_q[0] <= leg_q[0] + 32'd1;                 // read leg
          if (!wr_idle) leg_q[1] <= leg_q[1] + 32'd1;                 // write leg
          if (state_q != XIdle && rd_idle && wr_idle)
            leg_q[2] <= leg_q[2] + 32'd1;                            // setup
        end
      end
    end
  end
endmodule

// enable-0 fixture for the synthesis screen
module g6lc_apu_xfer_fixture
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_cmdrec_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
#(
  parameter bit          Enable = 1'b0,
  parameter apu_cfg_t    ApuCfg = ApuVenus,
  parameter int unsigned FifoDepth = 32
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  input  logic              work_valid_i,
  output logic              work_ready_o,
  input  apu_cmdexec_work_t work_i,
  input  apu_xfer_desc_t    xf_i,
  output logic              done_o,
  output apu_sh_done_t      done_pl_o,
  output logic              op_req_valid_o,
  input  logic              op_req_ready_i,
  output apu_objpay_req_t   op_req_o,
  input  logic              op_cpl_valid_i,
  output logic              op_cpl_ready_o,
  input  apu_objpay_cpl_t   op_cpl_i,
  input  logic [63:0]       ap_base_i,
  input  logic              flush_i,
  output logic              busy_o,
  output apu_dma_axi_req_t  axi_req_o,
  input  apu_dma_axi_resp_t axi_rsp_i
);
  g6lc_apu_xfer #(.Enable(Enable), .ApuCfg(ApuCfg),
                  .FifoDepth(FifoDepth)) i_dut (.*);
endmodule
