// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Direct-drive smoke bench for the raster engine (G1b first-pixel).
// The DUT is driven by an apu_rast_draw_t record; a TB-side shader
// stub answers the ShaderCore work port (VS: Position = {attr0.x,
// attr0.y, 0.5, 1.0} and varying loc0 = attr1; FS: color loc0 =
// FS-in loc0), a vgpages stub returns a fixed private base, and
// tb_apu_mp_mem backs the aperture.
//
//   case 1  CLEAR 32x32 R8G8B8A8 to (0.25, 0.5, 0.75, 1.0)
//   case 2  one triangle (front) with per-vertex colors, cull BACK —
//           every pixel vs an SV reference (same 16.8 edge functions,
//           same top-left rule, linear barycentrics since w=1), 1 LSB
//   case 3  same triangle wound back — fully culled, fb = fresh clear
//   case 3b same negative-shoelace winding declared CCW-front — the
//           internal v1/v2 swap must carry the varying records with it
//   case 4  two-triangle strip quad + scissor — only the scissor
//           region may be written
//   case 5  B8G8R8A8_SRGB flat colour — sRGB LUT encode + BGR order
//   case 6  SRC_ALPHA/ONE_MINUS_SRC_ALPHA blend, RGB-only mask —
//           dst alpha preserved
//   case 7  two overlapping triangles, D32 depth, LESS + write —
//           nearer wins, depth words checked
//   case 8  UINT16 indexed quad, vertexOffset 2, instance-rate
//           colour attr, 2 instances
//   case 9  clip-space clip: one vertex behind the camera (w<0) and
//           one past the far plane — coverage vs a double-precision
//           clip+raster reference, exact >=1px from clip edges, <=2%
//           mismatches allowed along them (count printed)
//   case 10 thin triangle: partially covered 2x2 quads — only
//           covered pixels may be written (helper lanes never reach
//           the ROP), exact coverage
//   case 11 SRC_ALPHA/ONE_MINUS_SRC_ALPHA on colour AND alpha with
//           full write mask — the vkcmp blend_layers configuration:
//           dst alpha is consumed and overwritten by the blend
module tb_g6lc_apu_rast;
  // TP5: -GVtxCacheEntries=N enables the vertex-cache reuse path in the
  // DUT (indexed, instance_count==1, pure-VS draws only).  Default 0 keeps
  // every case on the dormant bit-identical path; =256 runs case 15
  // (indexed+restart) through scatter-v1 and must still PASS.
  parameter int unsigned VtxCacheEntries = 0;
  // FP10-B: -GTileBufEn=1 enables the on-chip tile buffer + 4x4 HiZ
  // early-reject in the DUT; default 0 is the dormant bit-identical path.
  parameter bit TileBufEn = 1'b0;
  // W8: -GTessGsEn=1 enables the post-VS TES/GS vertex stages; default 0
  // is the dormant bit-identical path.
  parameter bit TessGsEn = 1'b0;
  // FP3: -GClearBurstBeats=N (1,2,4,8) enables the NR1 write-burst clear;
  // default 1 is the legacy single-beat path.  The tb_apu_mp_mem mock
  // models the §14.1 write-burst capture/response protocol.
  parameter int unsigned ClearBurstBeats = 1;
  // RP5: -GScanQuadsPerClk=2 enables the dual-quad empty-span skip in the
  // coverage scan; default 1 is the legacy single-quad path.
  parameter int unsigned ScanQuadsPerClk = 1;
  // FP6-B: -GInterpFmaLanes=4 enables quad-FMA vec4 varying/varying
  // interpolation + overlapped LE0/PXI/PY2; default 2 is legacy two-lane.
  parameter int unsigned InterpFmaLanes = 2;
  // FP10-C: -GRopFastEn=1 enables the ROP active-attachment priority skip
  // + 2-beat NR1 FS-out read burst; default 0 is the legacy scan.
  parameter bit RopFastEn = 1'b0;
  // Wave-4: -GInterpPipeEn=1 pipelines the quad-FMA interp chain
  // (requires -GInterpFmaLanes=4); -GRopWcEn=1 coalesces wq writes
  // through the NR1 write-combiner; -GVtxBurstEn=1 bursts the vertex
  // window gather.  All default 0 = legacy bit- and cycle-identical.
  parameter bit InterpPipeEn = 1'b0;
  parameter bit RopWcEn      = 1'b0;
  parameter bit VtxBurstEn   = 1'b0;
  // Wave-6: -GRastPipes=N (1,2,4) selects the parallel raster-pipe
  // cluster; default 1 is the single-pipe pass-through (bit-identical).
  // N>1 partitions the framebuffer into disjoint 16-row strips; the same
  // 97-case suite must still produce bit-identical pixels.
  parameter int unsigned RastPipes = 1;
  // Wave-7C: -GMpPorts=N selects the raster cluster's aperture memory
  // ports.  1 = all pipes share one arbitrated port (Wave-6 behaviour);
  // RastPipes = each pipe owns a dedicated port (zero arbitration).  The
  // single tb_apu_mp_mem instance is parameterised to N ports, all
  // sharing one gmem/apm backing store, so cross-port traffic sees the
  // same memory.  Default 1 is backward compatible.
  parameter int unsigned MpPorts = 1;
  // Wave-8B: -GShMultiInflight=0 restores the Wave-7 single-owner
  // sh_pend_q lock inside the raster cluster for A/B comparison; =1
  // (default) lets each raster pipe keep a concurrent tagged shader wave
  // in flight.  Ignored when RastPipes<=1.
  parameter bit ShMultiInflight = 1'b1;
  // Wave-35 Cut-A1: -GGeomFeEn=1 swaps the PW>1 cluster to the decoupled
  // geometry front-end (one standalone GeomFeOnly producer + PW PixBeMode
  // consumers, NE==PW+1 engines).  Default 0 is the legacy bit-identical
  // path.  Ignored when RastPipes<=1.
  parameter bit GeomFeEn = 1'b0;
  parameter int unsigned PrimFifoDepth = 0;
  parameter bit QuadPipeEn = 1'b0;
  parameter bit InterpAheadEn = 1'b0;
  parameter bit RopPipeEn = 1'b0;
  parameter bit DepthPipeEn = 1'b0;
  parameter bit TileFineEn = 1'b0;
  parameter bit RopBlendEn = 1'b0;
  parameter bit BatPipeEn = 1'b0;
  parameter bit TileRcacheEn = 1'b0;
  parameter bit PrimEarlyEn = 1'b0;
  // Engine count the cluster actually instantiates: GeomFeEn adds the
  // standalone producer as engine PW, so NE==RastPipes+1; every other
  // configuration keeps NE==RastPipes.  Drives the shader-slot count and
  // the PERFR class-counter summation range.
  localparam int unsigned NE_TB =
      (GeomFeEn && RastPipes > 1) ? RastPipes + 1 : RastPipes;
  // Front-end engine index for the hierarchical state probes below: under
  // GeomFeEn the gather/VS/TessGs/clip/setup front-end runs on the
  // standalone producer (engine RastPipes == i_geom_fe), while every
  // g_pipe[p<PW] is a pure PixBeMode consumer.  Legacy keeps it on pipe 0.
  // Raster-side probes (perf_hiz_rej_q) stay on g_pipe[0] — HiZ runs on
  // the consumers in both modes.
  localparam int unsigned FEP =
      (GeomFeEn && RastPipes > 1) ? RastPipes : 0;
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_srgb_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
  import g6lc_apu_vn_pkg::*;

  int checks = 0, cases = 0, fails = 0;
  longint cyc = 0, c0;
  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  always_ff @(posedge clk) cyc <= cyc + 1;

  // ---- aperture layout --------------------------------------------------
  localparam int unsigned APW  = 32'h40000;   // 1 MiB dense window
  localparam int unsigned PWB  = 32'h40000;   // private arena word base
  // 128 KiB private window covers the APU_RAST_SCRATCH_BYTES carve at
  // PG_BASE.  When VtxCacheEntries>0 the TP5 isvtx_w vertex-cache window
  // is appended at scratch_base+128 KiB (VTX_WIN_B = entries*168 B =
  // entries*42 words) inside the same ALLOC_PRIV, so the arena grows to
  // model it; =0 keeps the legacy 128 KiB carve (bit-identical).
  // Wave-6: each raster pipe carves its OWN disjoint scratch (the cluster
  // serialises the ALLOC_PRIV requests and the stub returns a distinct
  // base per pipe), so the private arena is RastPipes copies of the
  // per-pipe footprint SCRW, and consecutive pipe bases are SCRB bytes
  // apart.  RastPipes==1 reduces to the legacy single carve.
  localparam int unsigned SCRW = 32'h08000 +
      ((VtxCacheEntries != 0) ? (VtxCacheEntries * 42 + 64) : 0);
  // Wave-35: GeomFeEn adds the standalone producer engine, so the private
  // arena must hold NE_TB disjoint carves (every engine reaches S_ALLOC).
  localparam int unsigned PPW  = NE_TB * SCRW;
  localparam int unsigned SCRB = SCRW * 4;   // per-pipe carve stride (B)
  localparam int unsigned FB   = 32'h0001000; // framebuffer byte base
  localparam int unsigned FB2  = 32'h0004000; // MRT attachment-1 byte base
  // case-81 eight-attachment MRT: attachments 2..7 get distinct 0x1000
  // B8G8R8A8 regions in the free 0x9000..0xF000 window (between DB@0x8000
  // and VB@0x10000) so every attachment's write is independently visible.
  localparam int unsigned FB3  = 32'h0009000; // MRT attachment-2 byte base
  localparam int unsigned FB4  = 32'h000A000; // MRT attachment-3 byte base
  localparam int unsigned FB5  = 32'h000B000; // MRT attachment-4 byte base
  localparam int unsigned FB6  = 32'h000C000; // MRT attachment-5 byte base
  localparam int unsigned FB7  = 32'h000D000; // MRT attachment-6 byte base
  localparam int unsigned FB8  = 32'h000E000; // MRT attachment-7 byte base
  localparam int unsigned DB   = 32'h0008000; // depth buffer byte base
  localparam int unsigned VB   = 32'h0010000; // vertex buffer byte base
  localparam int unsigned PG_BASE = 32'h100000; // ALLOC_PRIV result
  localparam int unsigned FBP  = 32'd128;     // row pitch (align(32*4,64))

  // ---- DUT wiring ---------------------------------------------------------
  logic               w_v, w_r, w_done;
  apu_cmdexec_work_t  w_o = '0;
  apu_rast_draw_t     rd = '{op: APU_RAST_OP_NONE, default: '0};
  apu_sh_done_t       w_dpl;
  logic               shv, shr;
  logic [31:0]        shc;
  logic [7:0][31:0]   shim;
  logic [2:0]         shslot;
  apu_sh_desc_t       shdesc;
  logic [6:0]         shpn;
  logic [2047:0]      shpush;
  logic               shdone;
  apu_sh_done_t       shdone_pl;
  logic [MpPorts-1:0]  mpv, mpr, mpsv;
  apu_mp_req_t [MpPorts-1:0] mpreq;
  apu_mp_rsp_t [MpPorts-1:0] mprsp;
  // CS-2c: the cluster's dedicated ROP write-combiner apertures — one
  // per mp port (only port 0 is live when the pipes share a single
  // arbitrated aperture; all are constant-0 while RopWcEn==0).  Served
  // by extra tb_apu_mp_mem ports sharing the same backing store, so
  // aliasing reads still observe combiner writes in cycle order.
  logic [MpPorts-1:0]  ropv, ropr, roprspv;
  apu_mp_req_t [MpPorts-1:0] ropreq;
  apu_mp_rsp_t [MpPorts-1:0] roprsp;
  localparam int unsigned MemPorts = MpPorts + (RopWcEn ? MpPorts : 0);
  logic [MemPorts-1:0]        memv, memr, memsv;
  apu_mp_req_t [MemPorts-1:0] memreq;
  apu_mp_rsp_t [MemPorts-1:0] memrsp;
  logic               pgv, pgr, pgcv, pgcr;
  apu_vgpages_req_t   pgreq;
  apu_vgpages_cpl_t   pgcpl;
  logic               rbusy;
  logic [31:0]        scratch_base;
  logic               scratch_valid;

  logic [95:0] rstat;
  logic [127:0] qstat;
  g6lc_apu_rast_cluster #(.Enable(1'b1), .PerfCountersEn(1'b1),
                  .PerfClassEn(1'b1),
                  .VtxCacheEntries(VtxCacheEntries),
                  .TileBufEn(TileBufEn),
                  .TessGsEn(TessGsEn),
                  .ClearBurstBeats(ClearBurstBeats),
                  .ScanQuadsPerClk(ScanQuadsPerClk),
                  .InterpFmaLanes(InterpFmaLanes),
                  .RopFastEn(RopFastEn),
                  .InterpPipeEn(InterpPipeEn),
                  .RopWcEn(RopWcEn),
                  .VtxBurstEn(VtxBurstEn),
                  .RastPipes(RastPipes),
                  .MpPorts(MpPorts),
                  // Wave-8B: -GShMultiInflight=0 restores the Wave-7
                  // single-owner sh_pend_q lock for A/B; =1 (default)
                  // allows per-pipe concurrent tagged shader waves.
                  .ShMultiInflight(ShMultiInflight),
                  .QuadPipeEn(QuadPipeEn),
                  .InterpAheadEn(InterpAheadEn),
                  .RopPipeEn(RopPipeEn),
                  .DepthPipeEn(DepthPipeEn),
                  .TileFineEn(TileFineEn),
                  .RopBlendEn(RopBlendEn),
                  .BatPipeEn(BatPipeEn),
                  .TileRcacheEn(TileRcacheEn),
                  .PrimFifoDepth(PrimFifoDepth), .PrimEarlyEn(PrimEarlyEn),
                  .GeomFeEn(GeomFeEn)) dut (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .work_valid_i(w_v), .work_ready_o(w_r),
    .work_i(w_o), .rd_i(rd),
    .desc_i('{default: '0}), .push_n_i('0), .push_i('0),
    .done_o(w_done), .done_pl_o(w_dpl),
    .sh_work_valid_o(shv), .sh_work_ready_i(shr),
    .sh_ctype_o(shc), .sh_imm_o(shim), .sh_slot_o(shslot),
    .sh_desc_o(shdesc), .sh_push_n_o(shpn), .sh_push_o(shpush),
    .sh_done_i(shdone), .sh_done_pl_i(shdone_pl), .sh_done_tag_i(shdone_tag),
    .sh_work_tag_o(shwtag),
    .sh_drain_i(1'b0),
    .mp_req_valid_o(mpv), .mp_req_ready_i(mpr),
    .mp_req_o(mpreq),
    .mp_rsp_valid_i(mpsv), .mp_rsp_i(mprsp),
    .rop_mp_req_valid_o(ropv), .rop_mp_req_ready_i(ropr),
    .rop_mp_req_o(ropreq),
    .rop_mp_rsp_valid_i(roprspv), .rop_mp_rsp_i(roprsp),
    .pg_req_valid_o(pgv), .pg_req_ready_i(pgr), .pg_req_o(pgreq),
    .pg_cpl_valid_i(pgcv), .pg_cpl_ready_o(pgcr), .pg_cpl_i(pgcpl),
    .busy_o(rbusy),
    .stat_o(rstat),
    .qry_stat_o(qstat),
    .scratch_base_o(scratch_base), .scratch_valid_o(scratch_valid));

  tb_apu_mp_mem #(.N(MemPorts), .GMW(16), .APW(APW),
                  .PWB(PWB), .PPW(PPW)) i_mem (
    .clk_i(clk), .rst_ni(rst_n),
    .req_valid_i(memv), .req_ready_o(memr), .req_i(memreq),
    .rsp_valid_o(memsv), .rsp_o(memrsp));

  // CS-2c: mp apertures occupy mem ports 0..MpPorts-1; the ROP
  // write-combiner apertures occupy MpPorts..2*MpPorts-1 on the SAME
  // backing store.  RopWcEn==0 -> MemPorts==MpPorts and the rop inputs
  // are tied (the cluster's rop outputs are constant-0 anyway).
  for (genvar p = 0; p < MpPorts; p++) begin : g_mpmem
    assign memv[p]   = mpv[p];
    assign memreq[p] = mpreq[p];
    assign mpr[p]    = memr[p];
    assign mpsv[p]   = memsv[p];
    assign mprsp[p]  = memrsp[p];
  end
  if (RopWcEn) begin : g_ropmem
    for (genvar p = 0; p < MpPorts; p++) begin : g_ropmemp
      assign memv[MpPorts+p]   = ropv[p];
      assign memreq[MpPorts+p] = ropreq[p];
      assign ropr[p]           = memr[MpPorts+p];
      assign roprspv[p]        = memsv[MpPorts+p];
      assign roprsp[p]         = memrsp[MpPorts+p];
    end
  end else begin : g_ropidle
    assign ropr     = '1;
    assign roprspv  = '0;
    assign roprsp   = '0;
  end

  // Exact midpoint test in Q24. Products fit in 50 bits. Check both
  // excluded neighbours as well as every admitted input encoding.
  function automatic longint unsigned q24(input logic [31:0] x);
    return {40'b0,1'b1,x[22:0]} << (x[30:23] == 8'd127);
  endfunction
  initial begin : check_rcp_window
    logic [31:0] x, y;
    logic [32:0] r;
    for (int i=0; i<514; i++) begin
      x = 32'h3f7ffeff + i;
      r = dut.gen_on.g_pipe[0].i_rast.gen_on.f_rcp_window(x);
      y = r[31:0];
      assert (r[32] == (i > 0 && i < 513)) else $fatal(1,"window boundary %h",x);
      if (r[32]) begin
        assert (y >= 32'h3f7ffe02 && y <= 32'h3f800080 &&
                q24(x)*(q24(y-1)+q24(y)) < (64'd1 << 49) &&
                q24(x)*(q24(y)+q24(y+1)) > (64'd1 << 49))
          else $fatal(1,"reciprocal midpoint x=%h y=%h",x,y);
      end
    end
    $display("RCP_WINDOW PASS inputs=512 boundaries=2");
  end
  int unsigned edge_cycles[NE_TB], vary_cycles[NE_TB], div_wait[NE_TB], window_hits[NE_TB];
  int unsigned iw_xy[NE_TB], iw_zw[NE_TB], iw_vwrite[NE_TB];
  int unsigned iw_qfull[NE_TB], iw_bank_hold[NE_TB], iw_reused[NE_TB];
  int unsigned iw_grant[NE_TB], iw_wait[NE_TB], iw_zw_wait[NE_TB], iw_vw_wait[NE_TB], iw_pass[NE_TB];
  int unsigned iw_issue[NE_TB], iw_block[NE_TB], iw_resp[NE_TB];
  int unsigned iw_look[NE_TB];
  int unsigned iw_inline[NE_TB];
  // ---- summed FP0 class counters across all raster pipes ---------------
  // The cluster fans one g6lc_apu_rast out per 16-row strip; each pipe's
  // gen_cls partitions ITS OWN busy cycles.  The final report sums every
  // class counter across all NE_TB engines (RastPipes pixel pipes plus the
  // standalone GeomFeEn producer) and compares the total to the cluster's
  // summed busy (rstat[31:0]).  Index map: [0..10]=cyc_q,
  // [11]=mpw_q, [12]=mpn_q, [13]=fpw_q, [14]=fpn_q.
  logic [31:0] cls_cyc [NE_TB][15];
  logic [31:0] cls_tot [15];
  for (genvar p = 0; p < NE_TB; p++) begin : g_clsp
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        edge_cycles[p] <= 0; vary_cycles[p] <= 0; div_wait[p] <= 0; window_hits[p] <= 0;
        iw_xy[p] <= 0; iw_zw[p] <= 0; iw_vwrite[p] <= 0;
        iw_qfull[p] <= 0; iw_bank_hold[p] <= 0; iw_reused[p] <= 0;
        iw_grant[p] <= 0; iw_wait[p] <= 0; iw_zw_wait[p] <= 0; iw_vw_wait[p] <= 0; iw_pass[p] <= 0;
        iw_issue[p] <= 0; iw_block[p] <= 0; iw_resp[p] <= 0;
        iw_look[p] <= 0;
        iw_inline[p] <= 0;
      end else begin
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_edges) edge_cycles[p] <= edge_cycles[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_vary) vary_cycles[p] <= vary_cycles[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_div_wait) div_wait[p] <= div_wait[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_window_hit) window_hits[p] <= window_hits[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_xy) iw_xy[p] <= iw_xy[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_zw) iw_zw[p] <= iw_zw[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_vwrite) iw_vwrite[p] <= iw_vwrite[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_full) iw_qfull[p] <= iw_qfull[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_bank) iw_bank_hold[p] <= iw_bank_hold[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_reuse) iw_reused[p] <= iw_reused[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_lost_grant) iw_grant[p] <= iw_grant[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_wc_wait) iw_wait[p] <= iw_wait[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_zw_wait) iw_zw_wait[p] <= iw_zw_wait[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_vw_wait) iw_vw_wait[p] <= iw_vw_wait[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_pass) iw_pass[p] <= iw_pass[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_wc_wait) begin
          if (!dut.gen_on.g_pipe[p].i_rast.rop_mp_req_valid_o) iw_resp[p] <= iw_resp[p]+1;
          else if (!dut.gen_on.g_pipe[p].i_rast.rop_mp_req_ready_i) iw_block[p] <= iw_block[p]+1;
          else iw_issue[p] <= iw_issue[p]+1;
        end
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.interp_look) iw_look[p] <= iw_look[p]+1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.depth_inline_w) iw_inline[p] <= iw_inline[p]+1;
      end
    end
    for (genvar k = 0; k < 11; k++) begin : g_clsk
      assign cls_cyc[p][k] =
          dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.cyc_q[k];
    end
    assign cls_cyc[p][11] = dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.mpw_q;
    assign cls_cyc[p][12] = dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.mpn_q;
    assign cls_cyc[p][13] = dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.fpw_q;
    assign cls_cyc[p][14] = dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.fpn_q;
  end
  always_comb begin
    for (int k = 0; k < 15; k++) begin
      cls_tot[k] = '0;
      for (int p = 0; p < NE_TB; p++) cls_tot[k] += cls_cyc[p][k];
    end
  end

  task automatic show_writeback(input int p);
    $display("INTERP_WRITE id=%0d xy=%0d zw=%0d vw=%0d full=%0d bank=%0d reused=%0d", p, iw_xy[p], iw_zw[p], iw_vwrite[p], iw_qfull[p], iw_bank_hold[p], iw_reused[p]);
    $display("INTERP_ARB id=%0d drain_grant=%0d wc_wait=%0d zw_full=%0d vw_full=%0d passed=%0d", p, iw_grant[p], iw_wait[p], iw_zw_wait[p], iw_vw_wait[p], iw_pass[p]);
    assert (iw_wait[p] == iw_issue[p]+iw_block[p]+iw_resp[p]) else $fatal(1,"combiner wait accounting");
    $display("INTERP_WC id=%0d issue=%0d blocked=%0d response=%0d",p,iw_issue[p],iw_block[p],iw_resp[p]);
    $display("INTERP_LOOK id=%0d edges=%0d inline_z=%0d",p,iw_look[p],iw_inline[p]);
  endtask

  // ---- vgpages stub: ALLOC_PRIV answers with distinct carve bases ------
  // The cluster serialises the pipes' ALLOC_PRIV requests; each accept
  // hands out the next SCRB-byte-strided base inside the private arena so
  // every pipe gets a disjoint scratch.  The counter wraps at NE_TB —
  // each engine allocates exactly once per reset, so the live carves are
  // always disjoint (NE_TB==RastPipes+1 under GeomFeEn, else ==RastPipes).
  // RastPipes==1 always returns PG_BASE (legacy).
  assign pgr = 1'b1;
  logic [3:0] alloc_rr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pgcv <= 1'b0; pgcpl <= '0; alloc_rr <= '0;
    end else begin
      if (pgv && pgr) begin
        checks++;
        if (pgreq.bytes != 32'(APU_RAST_SCRATCH_BYTES) &&
            pgreq.bytes != 32'(APU_RAST_SCRATCH_BYTES + VtxCacheEntries*168))
          fail($sformatf("pg alloc bytes=%0d", pgreq.bytes));
        pgcv  <= 1'b1;
        pgcpl <= '{status: APU_VGPAGES_OK,
                  base: PG_BASE + alloc_rr * SCRB};
        alloc_rr <= (alloc_rr + 4'd1 == NE_TB) ? 4'd0
                                               : alloc_rr + 4'd1;
      end else if (pgcv && pgcr)
        pgcv <= 1'b0;
    end
  end

  // ---- shader stub ---------------------------------------------------------
  // Accepts each wave after a short delay, materialises the output
  // records straight into the backing store (the DUT reads them back
  // over the mp port), then pulses done.
  typedef enum logic [1:0] { SH_IDLE, SH_RUN, SH_DONE } shst_e;
  // Wave-8B: one independent execution slot per raster-pipe shader tag.
  // The cluster tags each dispatch with its pipe index (sh_work_tag_o);
  // slot[tag] runs the identical VS/FS stub concurrently with its
  // siblings and each completion drains back tagged (sh_done_tag_o) so
  // the cluster routes it to the originating pipe.  RastPipes==1 gives a
  // single slot and is bit/cycle-identical to the historical stub.
  // Wave-35: GeomFeEn adds the standalone producer engine (index PW), so
  // NSLOT tracks NE_TB (RastPipes+1) to give its VS waves a slot too.
  localparam int unsigned NSLOT = NE_TB;
  shst_e             shst_s [NSLOT];
  logic [31:0]       sctype_s [NSLOT];
  logic [7:0][31:0]  simm_s [NSLOT];
  int unsigned       si_s [NSLOT];
  int unsigned       sn_s [NSLOT];
  int unsigned       svd_s [NSLOT];
  // scalar shadows of the most recently completed wave — the edge-order
  // checks read the FS wave's ctype/imm after do_work returns.
  logic [31:0]       sh_ctype_q;
  logic [7:0][31:0]  sh_imm_q;
  logic [3:0]        shwtag;      // cluster -> stub dispatch tag
  logic [3:0]        shdone_tag;  // stub -> cluster completion tag
  logic [NSLOT-1:0]  done_pend;
  int unsigned       emit_slot;
  logic        sh_pos4 = 1'b0;   // 1: VS Position := loc0 verbatim
  // case 41 sampled point indices: first, row end, both sides of each
  // 63-vertex batch boundary, last (third batch)
  localparam int PT41 [8] = '{0, 31, 62, 63, 64, 125, 126, 129};
  // real -> binary32 bits (Verilator has no shortreal); exact for the
  // dyadic values the TB uses (truncates extra mantissa bits)
  function automatic logic [31:0] f2s(input real r);
    logic [63:0] d;
    d = $realtobits(r);
    if (d[62:0] == '0) return {d[63], 31'h0};
    return {d[63], 8'(int'(d[62:52]) - 1023 + 127), d[51:29]};
  endfunction
  int          sh_f8 = 0;        // FS stub slot-8 mode: 0=none,
                                 // 1=checkerboard discard, 2=FragDepth
  logic [31:0] sh_f8z = '0;      // FragDepth value for mode 2
  bit          dbg_f8 = 1'b0;
  // fragmentShaderBarycentric payload check: 0=off, 1=expect
  // persp==nopersp==lambda (all clip w = 1), 2=persp=(l/w)/sum(l/w)
  // with bv_w[] the per-vertex clip w's (sh_pos4 cases only)
  int          sh_bary = 0;
  real         bv_w [3] = '{1.0, 1.0, 1.0};
  bit          bary_seen = 1'b0;   // one-shot vertex-state dump per case
  // +perf_cohort: run only the 42 cases of the throughput origin capture
  // (apu-perf-baseline.json) so run-apu-perf.sh compares equal work.
  // Cases added later (6b-6h, 43 onward) are skipped; the unit stage
  // always runs the full bench.
  bit          perf_cohort = 1'b0;
  // TP5 perf sensitivity probe: +vscost=N injects N extra cycles per VS
  // vertex (models an expensive real vertex shader).  Default 0 = the
  // historical 1-vertex/cycle stub, bit-identical for every existing
  // case.  Used to measure the vertex-reuse break-even VS cost.
  int          sh_vcost = 0;
  // (per-vertex delay countdown svd_s[] is per-slot — see the Wave-8B
  //  shader-slot block above)
  // A1.3: FS batch observability — count batches and accumulate the
  // per-batch FrontFacing bits (imm[3].0) the DUT emits
  int          fs_batches = 0;
  int          ordered_records = 0;
  bit          check_order = 0;
  // +scale_constant: record-free FS control — fs_in_mask=0 and a constant
  // opaque-red loc0 write, isolating FS-in record traffic from colour.
  bit          scale_constant;
  logic [1:0]  fs_frontm  = '0;
  logic [31:0] fbsnap [1024];     // case-14 baseline framebuffer
  int          nb_a = 0, nb_b = 0; // case-14 per-draw batch counts

  // ---- Wave-8B tagged multi-slot shader stub -----------------------------
  // done_pend[s] marks a slot that finished and awaits its tagged done
  // pulse; emit_slot is the lowest pending slot so coincident finishes
  // drain one per cycle (the cluster's sh_done_i is a single pulse).
  // shr is high only when the presented tag's slot is free to accept.
  for (genvar s = 0; s < NSLOT; s++) begin : g_done_pend
    assign done_pend[s] = (shst_s[s] == SH_DONE);
  end
  always_comb begin
    emit_slot = NSLOT;
    for (int s = 0; s < NSLOT; s++)
      if (done_pend[s] && (emit_slot == NSLOT)) emit_slot = s;
  end
  logic shr_c;
  always_comb begin
    shr_c = 1'b0;
    for (int s = 0; s < NSLOT; s++)
      if ((4'(s) == shwtag) && (shst_s[s] == SH_IDLE)) shr_c = 1'b1;
  end
  assign shr = shr_c;
  bit inject_fs_fault_arm = 0;
  logic inject_fs_fault_done_q;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      shdone <= 1'b0; shdone_pl <= '0; shdone_tag <= 4'd0;
      sh_ctype_q <= '0; sh_imm_q <= '0;
      inject_fs_fault_done_q <= 1'b0;
      for (int s = 0; s < NSLOT; s++) begin
        shst_s[s]   <= SH_IDLE;
        sctype_s[s] <= '0; simm_s[s] <= '0;
        si_s[s]     <= 0;   sn_s[s]   <= 0; svd_s[s] <= 0;
      end
    end else begin
      shdone <= 1'b0; shdone_pl <= '0; shdone_tag <= 4'd0;
      if (!inject_fs_fault_arm) inject_fs_fault_done_q <= 1'b0;
      for (int s = 0; s < NSLOT; s++) begin
        unique case (shst_s[s])
          SH_IDLE: begin
            // accept the presented wave into its tagged slot
            if (shv && shr && (4'(s) == shwtag)) begin
              sctype_s[s] = shc;
              simm_s[s]   = shim;
              sn_s[s]     = int'(shim[0]);
              si_s[s]     = 0;
              svd_s[s]    = 0;
              if (shc == APU_SH_WORK_FS) begin
                if (shim[7] != 32'(check_order))
                  $fatal(1, "unexpected fragment ordering flag");
                if (check_order) begin
                  if (shim[0] != (ordered_records == 0 ? 64 : 4) ||
                      shim[5][3:0] != 4'he)
                    $fatal(1, "ordered batch count=%0d mask=%x", shim[0], shim[5]);
                  ordered_records <= ordered_records + shim[0];
                end
                fs_batches <= fs_batches + 1;
                fs_frontm  <= fs_frontm | (2'b01 << shim[3][0]);
              end
              shst_s[s] = SH_RUN;
            end
          end
          SH_RUN: begin
            if (sctype_s[s] == APU_SH_WORK_VS) begin
              // +vscost sensitivity: while svd_s counts down the vertex is
              // held (no re-write, no advance) — models per-vertex shader
              // latency.  svd_s==0 does the write then arms sh_vcost for
              // the NEXT vertex, so a wave of sn_s costs ~sn_s*(vcost+1).
              if (svd_s[s] == 0) begin
                // Position = {attr0.x, attr0.y, 0.5, 1.0} — or the raw
                // clip-space Position = loc0 when sh_pos4 (case 9);
                // varying loc0 = attr1 (vec4 at in+16)
                automatic int unsigned ib = int'(simm_s[s][1]);
                automatic int unsigned ob = int'(simm_s[s][2]);
                automatic int unsigned v  = si_s[s];
                if (sh_pos4) begin
                  for (int c = 0; c < 4; c++)
                    i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 4*c) >> 2)] =
                      i_mem.apm[apix((ib + v*APU_SH_ATTR_STRIDE + 4*c) >> 2)];
                end else begin
                  i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 0) >> 2)] =
                    i_mem.apm[apix((ib + v*APU_SH_ATTR_STRIDE + 0) >> 2)];
                  i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 4) >> 2)] =
                    i_mem.apm[apix((ib + v*APU_SH_ATTR_STRIDE + 4) >> 2)];
                  // Position.z = attr1.w (lets a case steer early-Z
                  // through the per-vertex colour alpha); w = 1.0
                  i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 8) >> 2)] =
                    i_mem.apm[apix((ib + v*APU_SH_ATTR_STRIDE + 28) >> 2)];
                  i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 12) >> 2)] =
                    32'h3F800000;
                end
                for (int c = 0; c < 4; c++)
                  i_mem.apm[apix((ob + v*APU_SH_VARY_STRIDE + 16 + 4*c) >> 2)] =
                    i_mem.apm[apix((ib + v*APU_SH_ATTR_STRIDE + 16 + 4*c) >> 2)];
                if (si_s[s] + 1 >= sn_s[s]) shst_s[s] = SH_DONE;
                else begin si_s[s] = si_s[s] + 1; svd_s[s] = sh_vcost; end
              end else begin
                svd_s[s] = svd_s[s] - 1;
              end
            end else begin
              // FS: fs_out[f].loc0 = fs_in[f].loc0 (varying slot at +16)
              automatic int unsigned ib = int'(simm_s[s][1]);
              automatic int unsigned ob = int'(simm_s[s][2]);
              automatic int unsigned f  = si_s[s];
              if (check_order) begin
                automatic int prim = (ordered_records - sn_s[s] + f) / 4;
                automatic logic [63:0] helpers = {simm_s[s][6], simm_s[s][5]};
                if (helpers[f] != (f%4 != 0) ||
                    i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE) >> 2)] != f2s(0.5 + (f%2)) ||
                    i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 4) >> 2)] != f2s(0.5 + ((f/2)%2)) ||
                    i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 16) >> 2)] != f2s((prim+1)/32.0))
                  $fatal(1, "ordered fragment mismatch prim=%0d lane=%0d", prim, f%4);
              end
              if (scale_constant) begin
                for (int c = 0; c < 4; c++)
                  i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 4*c) >> 2)] =
                      (c == 0 || c == 3) ? 32'h3f800000 : 32'h0;
              end else begin
                for (int c = 0; c < 4; c++)
                  i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 4*c) >> 2)] =
                    i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 16 + 4*c) >> 2)];
              end
              // MRT loc1 (case 47): constant marker colour, written
              // unconditionally — dead when ca_valid bit1 is clear.  Cyan
              // {r,g,b,a}={0,1,1,1} stays distinct from the interpolated
              // loc0 vertex colours so a wrong-location read is caught.
              i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 16) >> 2)] = 32'h00000000;
              i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 20) >> 2)] = 32'h3F800000;
              i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 24) >> 2)] = 32'h3F800000;
              i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 28) >> 2)] = 32'h3F800000;
              // MRT loc2..7 (case 81): constant marker colours for the six
              // upper attachments, likewise unconditional — dead when
              // ca_valid bits 2..7 are clear.  Each location is a distinct
              // {r,g,b,a} so all eight attachments stay independently
              // observable; on B8G8R8A8 the packed words are:
              //   loc2 {1,0,0,1}->FFFF0000 loc3 {0,0,1,1}->FF0000FF
              //   loc4 {1,1,0,1}->FFFFFF00 loc5 {0,1,0,1}->FF00FF00
              //   loc6 {1,0,1,1}->FFFF00FF loc7 {0,0,0,1}->FF000000
              for (int l = 2; l < 8; l++) begin
                automatic logic [31:0] m0, m1, m2, m3;
                case (l)
                  2: begin m0=32'h3F800000; m1=32'h0; m2=32'h0;
                            m3=32'h3F800000; end              // {1,0,0,1}
                  3: begin m0=32'h0; m1=32'h0; m2=32'h3F800000;
                            m3=32'h3F800000; end              // {0,0,1,1}
                  4: begin m0=32'h3F800000; m1=32'h3F800000; m2=32'h0;
                            m3=32'h3F800000; end              // {1,1,0,1}
                  5: begin m0=32'h0; m1=32'h3F800000; m2=32'h0;
                            m3=32'h3F800000; end              // {0,1,0,1}
                  6: begin m0=32'h3F800000; m1=32'h0; m2=32'h3F800000;
                            m3=32'h3F800000; end              // {1,0,1,1}
                  default: begin m0=32'h0; m1=32'h0; m2=32'h0;
                                 m3=32'h3F800000; end         // {0,0,0,1}
                endcase
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 16*l + 0) >> 2)]  = m0;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 16*l + 4) >> 2)]  = m1;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 16*l + 8) >> 2)]  = m2;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 16*l + 12) >> 2)] = m3;
              end
              // G3a-i slot-8 tail: word0 FragDepth, word1 discard flag,
              // word2 sample mask (all-ones), word3 = 0 — same layout
              // shwave's W_F8A/W_F8B emit.  FragCoord = fs_in slot0
              // {px+.5, py+.5, z, w}: the mode-1 checkerboard discards
              // ((px/8)+(py/8))&1 pixels like the vkcmp scene-8 FS.
              if (sh_f8 != 0) begin
                automatic int pxi, pyi;
                automatic logic [31:0] fx, fy, fl;
                fx = i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 0) >> 2)];
                fy = i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 4) >> 2)];
                pxi = f32f(fx); pyi = f32f(fy);
                fl = (sh_f8 == 1 &&
                      (((pxi >> 3) + (pyi >> 3)) & 1) != 0)
                     ? 32'd1 : 32'd0;
                if (dbg_f8 && sh_f8 != 0)
                  $display("[F8] f=%0d fx=%08x fy=%08x px=%0d py=%0d fl=%0d",
                           f, fx, fy, pxi, pyi, fl[0]);
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 128) >> 2)] = sh_f8z;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 132) >> 2)] = fl;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 136) >> 2)] =
                  32'hFFFFFFFF;
                i_mem.apm[apix((ob + f*APU_SH_ATTR_STRIDE + 140) >> 2)] = 32'h0;
              end
              // fragmentShaderBarycentric: FS-in +144 = persp {x,y,z},
              // +156 = nopersp {x,y,z} (24 B payload, 176 B stride).
              // sh_bary=1: all clip w = 1 so both halves must equal the
              // reference lambda; sh_bary=2: nopersp = lambda, persp =
              // (lambda_i/w_i)/sum_j(lambda_j/w_j) with bv_w[] vertex w's.
              if (sh_bary != 0) begin
                automatic int fpx, fpy, cov;
                automatic real lw [3], pw [3], ws;
                automatic logic [31:0] bw [6];
                // helper lanes (uncovered members of a covered 2x2 block)
                // carry a defined-but-outside lambda; only real fragments
                // are coverage-checked.  ref_lam fills lw[] either way.
                automatic logic [63:0] helpers = {simm_s[s][6], simm_s[s][5]};
                automatic bit is_help = helpers[f];
                fpx = f32f(i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 0) >> 2)]);
                fpy = f32f(i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 4) >> 2)]);
                cov = ref_lam(fpx, fpy, lw);
                for (int c = 0; c < 6; c++)
                  bw[c] = i_mem.apm[apix((ib + f*APU_SH_FSIN_STRIDE + 144 + 4*c) >> 2)];
                checks++;
                // one-shot per-case dump of the DUT's per-primitive vertex
                // state + this fragment's raw payload — diagnoses whether
                // a payload mismatch is geometric (vxi/vyi) or lambda-path
                if (sh_bary != 0 && !bary_seen) begin
                  bary_seen = 1'b1;
                  $display("BARYDBG mode=%0d f=%0d px(%0d,%0d) cov=%0d help=%0d",
                           sh_bary, f, fpx, fpy, cov, is_help);
                  $display("  vxi={%0d,%0d,%0d} vyi={%0d,%0d,%0d} vz={%0d,%0d,%0d}",
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vxi_q[0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.vxi_q[1],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vxi_q[2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.vyi_q[0],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vyi_q[1], dut.gen_on.g_pipe[FEP].i_rast.gen_on.vyi_q[2],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vz_q[0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.vz_q[1],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vz_q[2]);
                  $display("  ref_xi={%0d,%0d,%0d} ref_yi={%0d,%0d,%0d}",
                           ref_xi[0], ref_xi[1], ref_xi[2],
                           ref_yi[0], ref_yi[1], ref_yi[2]);
                  $display("  vrw={%h,%h,%h} lam={%h,%h,%h} pv={%h,%h,%h} rs=%h",
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vrw_q[0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.vrw_q[1],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.vrw_q[2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.lam_q[0],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.lam_q[1], dut.gen_on.g_pipe[FEP].i_rast.gen_on.lam_q[2],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.pv_q[0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pv_q[1],
                           dut.gen_on.g_pipe[FEP].i_rast.gen_on.pv_q[2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.rs_q);
                  $display("  bw={%h,%h,%h,%h,%h,%h} ref_lam={%g,%g,%g}",
                           bw[0], bw[1], bw[2], bw[3], bw[4], bw[5],
                           lw[0], lw[1], lw[2]);
                end
                if (!cov && !is_help) begin
                  fail($sformatf("bary frag %0d px(%0d,%0d) outside ref",
                                 f, fpx, fpy));
                end
                if (cov || is_help) begin
                  ws = 0.0;
                  for (int k = 0; k < 3; k++)
                    ws += lw[k] / bv_w[k];
                  for (int k = 0; k < 3; k++)
                    pw[k] = (lw[k] / bv_w[k]) / ws;
                  for (int k = 0; k < 3; k++) begin
                    automatic real gp = f2r(bw[k]);      // persp .xyz
                    automatic real gn = f2r(bw[3 + k]);  // nopersp .xyz
                    automatic real ep = (sh_bary == 1) ? lw[k] : pw[k];
                    automatic real en = lw[k];
                    checks += 2;
                    if (gp < ep - 2e-3 || gp > ep + 2e-3 ||
                        gn < en - 2e-3 || gn > en + 2e-3)
                      fail($sformatf(
                        "bary%s f=%0d px(%0d,%0d) k=%0d persp=%g exp=%g nopersp=%g exp=%g",
                        is_help ? "H" : "", f, fpx, fpy, k, gp, ep, gn, en));
                  end
                end
              end
              if (si_s[s] + 1 >= sn_s[s]) shst_s[s] = SH_DONE;
              else si_s[s] = si_s[s] + 1;
            end
          end
          SH_DONE: begin
            // emit this slot's tagged done only when it is the lowest
            // pending slot; otherwise hold SH_DONE for a later cycle.
            if (s == int'(emit_slot)) begin
              automatic bit do_fs_flt = inject_fs_fault_arm &&
                                        !inject_fs_fault_done_q &&
                                        (sctype_s[s] == APU_SH_WORK_FS);
              if (do_fs_flt) inject_fs_fault_done_q <= 1'b1;
              shdone     <= 1'b1;
              shdone_pl  <= '{code: do_fs_flt ? APU_SH_DONE_FAULT : APU_SH_DONE_OK,
                              wave: '0, pc: do_fs_flt ? 16'h0042 : 16'h0,
                              robust: '0, work_id: sctype_s[s]};
              shdone_tag <= 4'(s);
              sh_ctype_q <= sctype_s[s];
              sh_imm_q   <= simm_s[s];
              shst_s[s]  = SH_IDLE;
            end
          end
          default: shst_s[s] = SH_IDLE;
        endcase
      end
    end
  end

  // ---- helpers --------------------------------------------------------------
  // local mirror of tb_apu_mp_mem's compressed aperture index:
  // [0,APW) dense, [PWB,PWB+PPW) packed at [APW,APW+PPW)
  function automatic int unsigned apix(input int unsigned w);
    if (w < APW) return w;
    if (w >= PWB && w < PWB + PPW) return APW + (w - PWB);
    $fatal(1, "aperture word %0d past dense model", w);
    return 0;
  endfunction

  function automatic int unsigned apw_i(input int unsigned byt);
    return apix(byt >> 2);
  endfunction

  // fb pixel {a,b,g,r} packed (R8G8B8A8_UNORM, little-endian byte order)
  function automatic logic [31:0] fbpx(input int x, input int y);
    return i_mem.apm[apw_i(FB + y*FBP + x*4)];
  endfunction

  // MRT attachment-1 pixel (B8G8R8A8_UNORM -> {a,r,g,b} packed)
  function automatic logic [31:0] fb2px(input int x, input int y);
    return i_mem.apm[apw_i(FB2 + y*FBP + x*4)];
  endfunction

  // case-81 generic colour-attachment pixel at an arbitrary byte base
  // (B8G8R8A8_UNORM -> {a,r,g,b} packed), used for attachments 2..7.
  function automatic logic [31:0] fbatpx(input int unsigned base,
                                         input int x, input int y);
    return i_mem.apm[apw_i(base + y*FBP + x*4)];
  endfunction

  // R8_UNORM pixel: 1 B/px, w=32 -> row pitch align(32,64)=64 B,
  // four pixels per 32-bit memory word
  function automatic logic [7:0] r8px(input int x, input int y);
    logic [31:0] w;
    w = i_mem.apm[apw_i(FB + y*64 + (x & ~3))];
    return w[8*(x & 3) +: 8];
  endfunction

  // R8G8_UNORM pixel {g,r}: 2 B/px, w=32 -> row pitch 64 B,
  // two pixels per 32-bit memory word
  function automatic logic [15:0] rg8px(input int x, input int y);
    logic [31:0] w;
    w = i_mem.apm[apw_i(FB + y*64 + ((x & ~1) * 2))];
    return w[16*(x & 1) +: 16];
  endfunction

  // RGBA16F pixel: 8 B/px, w=32 -> row pitch align(32*8,64)=256 B,
  // one whole pixel per 64-bit beat = two adjacent 32-bit words.
  // Returns {A16,B16,G16,R16} — the same packing rop_pix64 forms.
  function automatic logic [63:0] px16f(input int x, input int y);
    logic [31:0] w0, w1;
    w0 = i_mem.apm[apw_i(FB + y*256 + x*8)];
    w1 = i_mem.apm[apw_i(FB + y*256 + x*8 + 4)];
    return {w1, w0};
  endfunction

  // fp16 bits -> real value (for tolerance checks against the
  // double-precision ref_px interpolation oracle)
  function automatic real f16r(input logic [15:0] h);
    int signed e;
    int        m;
    real       v;
    e = h[14:10]; m = h[9:0];
    if (e == 0)      v = real'(m) * 5.9604644775390625e-8;   // m*2^-24
    else if (e == 31) v = 0.0;                              // inf/nan: n/a
    else             v = (1.0 + real'(m) / 1024.0) *
                         (2.0 ** real'(e - 15));
    return h[15] ? -v : v;
  endfunction

  // VS-input word.  Vertex 0, byte offset within the 144-byte record.
  // Wave-35: the vs_in scratch base the gather writes through.  Legacy
  // (GeomFeEn==0) every pipe gathers every draw redundantly, so slot-0's
  // PG_BASE record is canonical.  Under GeomFeEn the dedicated producer
  // (g_pipe index FEP) is the SOLE gatherer and lands in whatever ALLOC
  // slot the cluster granted — not necessarily slot 0 — so read its live
  // scratch base (vsi_q == carve base since OFF_VSI==0).
  wire [31:0] vsin_base;
  if (GeomFeEn) begin : g_vsinb_fe
    assign vsin_base = dut.gen_on.g_pipe[FEP].i_rast.gen_on.vsi_q;
  end else begin : g_vsinb_no
    assign vsin_base = PG_BASE;
  end
  int vs_inv, vtx_writes, vtx_reads;
  wire [63:0] cache_start = {32'b0,scratch_base} + 64'h20000;
  always @(posedge clk) begin
    if(w_v && w_r) begin
      vs_inv <= 0; vtx_writes <= 0; vtx_reads <= 0;
    end else begin
      if(shv && shr && shc==APU_SH_WORK_VS) vs_inv <= vs_inv+int'(shim[0]);
      // The sole geometry producer uses the ordinary port zero.
      if(scratch_valid && mpv[0] && mpr[0] && mpreq[0].dom &&
         mpreq[0].addr>=cache_start && mpreq[0].addr<cache_start+168*VtxCacheEntries) begin
        if(mpreq[0].we) vtx_writes <= vtx_writes+1;
        else vtx_reads <= vtx_reads+1;
      end
    end
  end
  function automatic logic [31:0] vsin(input int off);
    return i_mem.apm[apw_i(vsin_base + 32'(off))];
  endfunction

  // depth word (D32) at pixel
  function automatic logic [31:0] dbpx(input int x, input int y);
    return i_mem.apm[apw_i(DB + y*FBP + x*4)];
  endfunction

  // depth word (D16_UNORM) at pixel: 2 B per pixel, row pitch 64
  function automatic logic [15:0] dbpx16(input int x, input int y);
    logic [31:0] w;
    w = i_mem.apm[apw_i(DB + y*64 + x*2)];
    return w[16*(x & 1) +: 16];
  endfunction

  // floor() of a non-negative f32 bit pattern (pixel coords are
  // exact .5 values well below 2^23)
  function automatic int f32f(input logic [31:0] w);
    int e; longint m;
    e = int'(w[30:23]);
    if (w[31] || e < 127) return 0;
    m = (longint'(1) << 23) | longint'(w[22:0]);
    if (e - 127 >= 31) return 32'h7FFFFFFF;
    return int'((m << (e - 127)) >> 23);
  endfunction

  // fp32 -> real (normal finite range; payload/bary values are small
  // positives but the decoder is general for |v| < 2^64)
  function automatic real f2r(input logic [31:0] w);
    int e; longint m; real v; int sh;
    e = int'(w[30:23]); m = longint'(w[22:0]);
    if (e == 0) return 0.0;          // zero/subnormal (payload range)
    v = real'((longint'(1) << 23) | m);
    sh = e - 150;                     // value = m * 2^(e-150)
    for (int k = 0; k < sh; k++)      v = v * 2.0;
    for (int k = 0; k < -sh; k++)     v = v / 2.0;
    return w[31] ? -v : v;
  endfunction

  // screen-space lambda weights for pixel (px,py) — same int16.8 edge
  // math as ref_px/ref_pxf; returns 1 when covered, l[0..2] = the three
  // vertex weights (sum 1).  Used by the fragmentShaderBarycentric
  // payload check: BaryCoordNoPerspKHR must equal l[], and
  // BaryCoordKHR must equal (l_i/w_i)/sum(l_j/w_j).
  function automatic int ref_lam(input int px, input int py,
                                 output real l[3]);
    int signed cx, cy;
    longint signed e[3], ar;
    logic [2:0] tl;
    int x0, x1, x2, y0, y1, y2;
    x0 = ref_xi[0]; x1 = ref_xi[1]; x2 = ref_xi[2];
    y0 = ref_yi[0]; y1 = ref_yi[1]; y2 = ref_yi[2];
    cx = px*256 + 128;
    cy = py*256 + 128;
    ar = longint'(x1-x0)*longint'(y2-y0) -
         longint'(x2-x0)*longint'(y1-y0);
    e[0] = longint'(x2-x1)*longint'(cy-y1) -
           longint'(y2-y1)*longint'(cx-x1);
    e[1] = longint'(x0-x2)*longint'(cy-y2) -
           longint'(y0-y2)*longint'(cx-x2);
    e[2] = longint'(x1-x0)*longint'(cy-y0) -
           longint'(y1-y0)*longint'(cx-x0);
    tl[0] = (y1 > y2) || (y1 == y2 && x1 < x2);
    tl[1] = (y2 > y0) || (y2 == y0 && x2 < x0);
    tl[2] = (y0 > y1) || (y0 == y1 && x0 < x1);
    // l[] is the unclamped barycentric triple — defined even outside
    // the triangle (helper lanes sit there), so fill it unconditionally
    // and let the return value carry the coverage verdict.
    for (int k = 0; k < 3; k++)
      l[k] = real'(e[k]) / real'(ar);
    return ((e[0] > 0 || (e[0] == 0 && tl[0])) &&
            (e[1] > 0 || (e[1] == 0 && tl[1])) &&
            (e[2] > 0 || (e[2] == 0 && tl[2])));
  endfunction

  // fp32 -> 12-bit linear index (mirror of the DUT's f_f32_u12, used
  // to pick the expected APU_SRGB_ENC entry)
  function automatic logic [11:0] f_u12(input logic [31:0] f);
    logic [39:0] p;
    logic [8:0]  sh;
    p  = 40'({1'b1, f[22:0]}) * 40'd4095;
    sh = 9'd150 - {1'b0, f[30:23]};
    if (f[31])              return 12'h000;
    if (f[30:23] == 8'h00)  return 12'h000;
    if (f[30:23] >= 8'd127) return 12'hFFF;
    return 12'((p + (40'h1 << (sh - 9'd1))) >> sh);
  endfunction

  // per-byte compare with ±tol; returns 1 on any channel off
  function automatic logic px_bad(input logic [31:0] got,
                                  input logic [31:0] exp,
                                  input int tol);
    for (int c = 0; c < 4; c++) begin
      automatic int dv = int'(got[8*c +: 8]) - int'(exp[8*c +: 8]);
      if (dv < -tol || dv > tol) return 1'b1;
    end
    return 1'b0;
  endfunction

  task automatic apwr(input int unsigned byt, input logic [31:0] v);
    i_mem.apm[apw_i(byt)] = v;
  endtask

  task automatic fail(input string s);
    fails = fails + 1;
    $display("FAIL %s", s);
  endtask

  // submit one work record and wait for completion (cycle-bounded).
  // ready is combinational, so valid is held until a negedge where
  // ready is seen high (the accept is the following posedge), then
  // dropped at the next negedge.
  task automatic do_work(input apu_rast_draw_t d,
                         input logic [31:0] ctype);
    int t0 = 0;
    rd = d;
    w_o.ctype = ctype;
    // wait for the engine idle (ready is comb off st==IDLE, sampled
    // mid-cycle at negedge), then hold valid for exactly one posedge
    do @(negedge clk); while (!w_r);
    w_v = 1'b1;
    @(negedge clk) w_v = 1'b0;
    while (!w_done && t0 < 4000000) begin
      @(negedge clk); t0++;
    end
    if (!w_done) begin fail("work timeout"); return; end
  endtask

  // ---- reference rasterizer (same int math as the DUT) ----------------------
  // screen coords (16.8) and per-vertex color (float as real)
  int           ref_xi[3], ref_yi[3];
  real          ref_col[3][4];
  // per-pixel reference color -> packed pixel (RGBA order)
  function automatic logic [31:0] ref_px(input int px, input int py);
    int signed cx, cy;
    longint signed e[3], ar;
    logic [2:0] tl;
    int x0, x1, x2, y0, y1, y2;
    real l[3], cc[4];
    x0 = ref_xi[0]; x1 = ref_xi[1]; x2 = ref_xi[2];
    y0 = ref_yi[0]; y1 = ref_yi[1]; y2 = ref_yi[2];
    cx = px*256 + 128;
    cy = py*256 + 128;
    ar = longint'(x1-x0)*longint'(y2-y0) -
         longint'(x2-x0)*longint'(y1-y0);
    // same sign convention as the DUT: d × (P - anchor), interior
    // positive for a positive-area (post-swap) winding
    e[0] = longint'(x2-x1)*longint'(cy-y1) -
           longint'(y2-y1)*longint'(cx-x1);
    e[1] = longint'(x0-x2)*longint'(cy-y2) -
           longint'(y0-y2)*longint'(cx-x2);
    e[2] = longint'(x1-x0)*longint'(cy-y0) -
           longint'(y1-y0)*longint'(cx-x0);
    tl[0] = (y1 > y2) || (y1 == y2 && x1 < x2);
    tl[1] = (y2 > y0) || (y2 == y0 && x2 < x0);
    tl[2] = (y0 > y1) || (y0 == y1 && x0 < x1);
    if (!((e[0] > 0 || (e[0] == 0 && tl[0])) &&
          (e[1] > 0 || (e[1] == 0 && tl[1])) &&
          (e[2] > 0 || (e[2] == 0 && tl[2]))))
      return 32'hFFFF_FFFF;              // outside
    for (int k = 0; k < 3; k++)
      l[k] = real'(e[k]) / real'(ar);
    for (int c = 0; c < 4; c++) begin
      cc[c] = l[0]*ref_col[0][c] + l[1]*ref_col[1][c] +
              l[2]*ref_col[2][c];
      if (cc[c] < 0.0) cc[c] = 0.0;
      if (cc[c] > 1.0) cc[c] = 1.0;
    end
    return {8'($rtoi(cc[3]*255.0 + 0.5)),
            8'($rtoi(cc[2]*255.0 + 0.5)),
            8'($rtoi(cc[1]*255.0 + 0.5)),
            8'($rtoi(cc[0]*255.0 + 0.5))};
  endfunction

  // real-valued sibling of ref_px: same coverage + barycentric
  // interpolation, but returns the four f32-domain channels unclamped
  // to u8 so fp16 attachment checks can tolerance-compare.  covered=0
  // marks an outside pixel.
  function automatic int ref_pxf(input int px, input int py,
                                 output real cc[4]);
    int signed cx, cy;
    longint signed e[3], ar;
    logic [2:0] tl;
    int x0, x1, x2, y0, y1, y2;
    real l[3];
    x0 = ref_xi[0]; x1 = ref_xi[1]; x2 = ref_xi[2];
    y0 = ref_yi[0]; y1 = ref_yi[1]; y2 = ref_yi[2];
    cx = px*256 + 128;
    cy = py*256 + 128;
    ar = longint'(x1-x0)*longint'(y2-y0) -
         longint'(x2-x0)*longint'(y1-y0);
    e[0] = longint'(x2-x1)*longint'(cy-y1) -
           longint'(y2-y1)*longint'(cx-x1);
    e[1] = longint'(x0-x2)*longint'(cy-y2) -
           longint'(y0-y2)*longint'(cx-x2);
    e[2] = longint'(x1-x0)*longint'(cy-y0) -
           longint'(y1-y0)*longint'(cx-x0);
    tl[0] = (y1 > y2) || (y1 == y2 && x1 < x2);
    tl[1] = (y2 > y0) || (y2 == y0 && x2 < x0);
    tl[2] = (y0 > y1) || (y0 == y1 && x0 < x1);
    if (!((e[0] > 0 || (e[0] == 0 && tl[0])) &&
          (e[1] > 0 || (e[1] == 0 && tl[1])) &&
          (e[2] > 0 || (e[2] == 0 && tl[2]))))
      return 0;                             // outside
    for (int k = 0; k < 3; k++)
      l[k] = real'(e[k]) / real'(ar);
    for (int c = 0; c < 4; c++) begin
      cc[c] = l[0]*ref_col[0][c] + l[1]*ref_col[1][c] +
              l[2]*ref_col[2][c];
      if (cc[c] < 0.0) cc[c] = 0.0;
      if (cc[c] > 1.0) cc[c] = 1.0;
    end
    return 1;
  endfunction

  // draw record skeleton for the smoke cases
  function automatic apu_rast_draw_t mk_draw();
    apu_rast_draw_t d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_DRAW;
    d.vs_slot = 3'd0; d.fs_slot = 3'd1;
    d.fs_in_mask = 8'h01;
    d.topology = 8'd3;
    d.poly_mode = 2'd0;          // VkPolygonMode FILL (raw, as vnfront stores it)
    d.cull = 2'b10;              // BACK
    // Vulkan face orientation: front under CW frontFace means a
    // POSITIVE framebuffer shoelace (the spec's signed area is the
    // negated shoelace).  The smoke geometry is wound that way, so
    // CW keeps every case's coverage identical.
    d.front_ccw = 1'b0;
    d.attr[0] = '{loc: 3'd0, binding: 2'd0,
                  fmt: APU_RAST_VF_RG32_SFLOAT, offset: 12'd0,
                  valid: 1'b1};
    d.attr[1] = '{loc: 3'd1, binding: 2'd0,
                  fmt: APU_RAST_VF_RGBA32_SFLOAT, offset: 12'd8,
                  valid: 1'b1};
    d.vb_base[0] = VB; d.vb_size[0] = 32'h10000; d.vb_stride[0] = 16'd24;
    d.ib_type = 2'd0;
    d.vp = '{x: 32'h00000000, y: 32'h00000000,
             w: 32'h42000000, h: 32'h42000000,   // 32.0
             minz: 32'h00000000, maxz: 32'h3F800000};
    d.sc_x = 0; d.sc_y = 0; d.sc_w = 16'd32; d.sc_h = 16'd32;
    d.ca[0] = '{base: FB, size: 32'h1000, w: 16'd32, h: 16'd32,
                fmt: 8'(APU_IMG_FMT_R8G8B8A8_UNORM), mips: 5'd1,
                layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca_valid = 4'h1;
    for (int i = 0; i < 4; i++) d.blend[i].mask = 4'hF;
    d.vertex_count = 3; d.instance_count = 1;
    return d;
  endfunction

  function automatic apu_rast_draw_t mk_clear();
    apu_rast_draw_t d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.ca[0] = '{base: FB, size: 32'h1000, w: 16'd32, h: 16'd32,
                fmt: 8'(APU_IMG_FMT_R8G8B8A8_UNORM), mips: 5'd1,
                layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca_valid = 4'h1;
    return d;
  endfunction

  // write one vertex {x,y} + {r,g,b,a} (f32 bit patterns) at vb index i
  task automatic put_vert(input int i,
                          input logic [31:0] x, input logic [31:0] y,
                          input logic [31:0] r, input logic [31:0] g,
                          input logic [31:0] b, input logic [31:0] a);
    apwr(VB + i*24 + 0,  x);
    apwr(VB + i*24 + 4,  y);
    apwr(VB + i*24 + 8,  r);
    apwr(VB + i*24 + 12, g);
    apwr(VB + i*24 + 16, b);
    apwr(VB + i*24 + 20, a);
  endtask

  // ---- G2b case-9 machinery -------------------------------------------------
  // fpnew issue counter: an op counts as clip work when its return
  // state stays inside the S_OC_*/S_CP_* block of the DUT's st_e
  // (S_OC_G1=110 .. S_CP_PDN=140 — keep in sync with g6lc_apu_rast.sv)
  int  clip_fpop = 0;
  bit  clip_arm = 1'b0;
  bit  clip_iss_d = 1'b0;
  // count accepted jobs, not fp_iss_q-high cycles: the strobe now
  // stays up until the *targeted* unit is ready, which can be more
  // than one cycle for a busy divider
  always_ff @(posedge clk) begin
    clip_iss_d <= dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_iss_q;
    if (clip_arm && clip_iss_d && !dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_iss_q &&
        dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_ret_q >= 8'd110 && dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_ret_q <= 8'd140)
      clip_fpop <= clip_fpop + 1;
  end

`ifdef RAST_TRC
  logic [7:0] lst = 8'hFF;
  always_ff @(posedge clk) begin
    if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.st_q != lst) begin
      $display("[ST] %0d st=%0d fret=%0d iss=%0d ce=%0d cn=%0d co=%0d cpl=%0d ceb=%0d cfan=%0d cpn=%0d",
               cyc, dut.gen_on.g_pipe[FEP].i_rast.gen_on.st_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_ret_q,
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.fp_iss_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.ce_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.cn_q,
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.co_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.cpl_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.ceb_q,
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.cfan_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.cpn_q);
      lst <= dut.gen_on.g_pipe[FEP].i_rast.gen_on.st_q;
    end
    if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.st_q == 8'd113)
      $display("[OC] %0d oc=%b%b%b p0=%08x %08x %08x %08x p1=%08x %08x %08x %08x p2=%08x %08x %08x %08x clip=%0d cpm=%b",
               cyc, dut.gen_on.g_pipe[FEP].i_rast.gen_on.oc_q[0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.oc_q[1],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.oc_q[2],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[0][0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[0][1],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[0][2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[0][3],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[1][0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[1][1],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[1][2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[1][3],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[2][0], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[2][1],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[2][2], dut.gen_on.g_pipe[FEP].i_rast.gen_on.pos_q[2][3],
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.clip_q, dut.gen_on.g_pipe[FEP].i_rast.gen_on.cpm_q);
  end
`endif

  // double-precision Sutherland–Hodgman mirror: same five planes and
  // signed distances as the RTL — near z>=0, far z<=w, w>=1e-5,
  // |x|<=4096w, |y|<=4096w
  real c9p[9][4];
  int  c9tag[9];      // plane+1 that produced the vertex (0 = original)
  int  c9n;

  function automatic real c9pd(input real p[4], input int pl);
    real ax, ay;
    ax = (p[0] < 0.0) ? -p[0] : p[0];
    ay = (p[1] < 0.0) ? -p[1] : p[1];
    case (pl)
      0:       c9pd = p[2];
      1:       c9pd = p[3] - p[2];
      2:       c9pd = p[3] - 1.0e-5;
      3:       c9pd = 4096.0*p[3] - ax;
      default: c9pd = 4096.0*p[3] - ay;
    endcase
  endfunction

  // round-to-nearest-even (the DUT's fpnew F2I mode)
  function automatic longint c9rne(input real x);
    real    fl, fr;
    longint lo;
    fl = $floor(x); fr = x - fl; lo = longint'(fl);
    if (fr > 0.5)      c9rne = lo + 1;
    else if (fr < 0.5) c9rne = lo;
    else               c9rne = (lo % 2 != 0) ? lo + 1 : lo;
  endfunction

  task automatic c9clip(input real v0[4], input real v1[4],
                        input real v2[4]);
    real ip[9][4], op[9][4];
    int  itg[9], otg[9];
    int  ni, no;
    bit  anyo;
    ni = 3;
    for (int c = 0; c < 4; c++) begin
      ip[0][c] = v0[c]; ip[1][c] = v1[c]; ip[2][c] = v2[c];
    end
    itg[0] = 0; itg[1] = 0; itg[2] = 0;
    for (int pl = 0; pl < 5; pl++) begin
      anyo = 1'b0;
      for (int i = 0; i < ni; i++)
        if (c9pd(ip[i], pl) < 0.0) anyo = 1'b1;
      if (anyo) begin
        no = 0;
        for (int i = 0; i < ni; i++) begin
          int  j;
          real da, db, t;
          j  = (i + 1 == ni) ? 0 : i + 1;
          da = c9pd(ip[i], pl); db = c9pd(ip[j], pl);
          if (da >= 0.0 && db >= 0.0) begin           // in->in: copy b
            for (int c = 0; c < 4; c++) op[no][c] = ip[j][c];
            otg[no] = itg[j]; no++;
          end else if (da >= 0.0) begin               // in->out: isect
            t = da/(da - db);
            for (int c = 0; c < 4; c++)
              op[no][c] = ip[i][c] + t*(ip[j][c] - ip[i][c]);
            otg[no] = pl + 1; no++;
          end else if (db >= 0.0) begin               // out->in: isect, b
            t = da/(da - db);
            for (int c = 0; c < 4; c++)
              op[no][c] = ip[i][c] + t*(ip[j][c] - ip[i][c]);
            otg[no] = pl + 1; no++;
            for (int c = 0; c < 4; c++) op[no][c] = ip[j][c];
            otg[no] = itg[j]; no++;
          end                                         // out->out: none
        end
        ni = no;
        for (int i = 0; i < ni; i++) begin
          for (int c = 0; c < 4; c++) ip[i][c] = op[i][c];
          itg[i] = otg[i];
        end
      end
    end
    c9n = ni;
    for (int i = 0; i < ni; i++) begin
      for (int c = 0; c < 4; c++) c9p[i][c] = ip[i][c];
      c9tag[i] = itg[i];
    end
  endtask

  // projected clip vertex in screen px (double): ndc -> 32x32 viewport
  function automatic real c9sx(input int i);
    return c9p[i][0]/c9p[i][3] * 16.0 + 16.0;
  endfunction
  function automatic real c9sy(input int i);
    return c9p[i][1]/c9p[i][3] * 16.0 + 16.0;
  endfunction

  // 1 if the pixel centre is covered by any fan tri — same edge-fn +
  // top-left convention as ref_px, on the double-projected clip verts
  function automatic bit c9cov(input int px, input int py);
    int cxx, cyy;
    cxx = px*256 + 128; cyy = py*256 + 128;
    c9cov = 1'b0;
    for (int f = 1; f + 1 < c9n; f++) begin
      longint signed e0, e1, e2;
      longint signed x0, y0, x1, y1, x2, y2;
      bit tl0, tl1, tl2;
      x0 = c9rne(c9sx(0)*256.0);   y0 = c9rne(c9sy(0)*256.0);
      x1 = c9rne(c9sx(f)*256.0);   y1 = c9rne(c9sy(f)*256.0);
      x2 = c9rne(c9sx(f+1)*256.0); y2 = c9rne(c9sy(f+1)*256.0);
      e0 = (x2-x1)*(cyy-y1) - (y2-y1)*(cxx-x1);
      e1 = (x0-x2)*(cyy-y2) - (y0-y2)*(cxx-x2);
      e2 = (x1-x0)*(cyy-y0) - (y1-y0)*(cxx-x0);
      tl0 = (y1 > y2) || (y1 == y2 && x1 < x2);
      tl1 = (y2 > y0) || (y2 == y0 && x2 < x0);
      tl2 = (y0 > y1) || (y0 == y1 && x0 < x1);
      if ((e0 > 0 || (e0 == 0 && tl0)) &&
          (e1 > 0 || (e1 == 0 && tl1)) &&
          (e2 > 0 || (e2 == 0 && tl2)))
        c9cov = 1'b1;
    end
  endfunction

  // 1 if the pixel centre lies within 1px of a polygon edge that the
  // clip produced or shortened (at least one endpoint tag != 0) — the
  // region where f32 clip math may legitimately differ from double
  function automatic bit c9nced(input int px, input int py);
    real cx, cy;
    cx = px + 0.5; cy = py + 0.5;
    c9nced = 1'b0;
    for (int i = 0; i < c9n; i++) begin
      int  j;
      real ax, ay, bx, by, vx, vy, wx, wy, tt, dx, dy;
      j = (i + 1 == c9n) ? 0 : i + 1;
      if (c9tag[i] != 0 || c9tag[j] != 0) begin
        ax = c9sx(i); ay = c9sy(i); bx = c9sx(j); by = c9sy(j);
        vx = bx - ax; vy = by - ay; wx = cx - ax; wy = cy - ay;
        tt = (vx*vx + vy*vy > 0.0) ? (wx*vx + wy*vy)/(vx*vx + vy*vy)
                                   : 0.0;
        if (tt < 0.0) tt = 0.0;
        if (tt > 1.0) tt = 1.0;
        dx = wx - tt*vx; dy = wy - tt*vy;
        if (dx*dx + dy*dy < 1.0) c9nced = 1'b1;
      end
    end
  endfunction

  // ---- stimulus ------------------------------------------------------------
  apu_rast_draw_t d;
  logic [31:0] ex, got;
  int mism;
  int c2_cyc;
  int occ0;
  int hiz0;
  // W8 TES/GS counter snapshots (free-running, diffed across each draw)
  int tess0, gsp0, gsv0;
  bit gsc0;

  // One fresh simulation per width. The normal 32x32 corpus cannot hit
  // x[5], so it cannot distinguish four from eight active owners.
  bit scale_clear;
  int clear_beats, scale_width, scale_depth, scale_blend, scale_batches, scale_fault;
  bit scale_skip_coord;
  int mp_blocked[NE_TB], prim_blocked[NE_TB], barrier_wait[NE_TB];
  int queued_hits[NE_TB], cast_ahead[NE_TB], drain_pixels[NE_TB], overlap[NE_TB];
  int dpipe_hits[NE_TB], rcache_hits[NE_TB];
  int unsigned fsi_beats[NE_TB], fsi_frags[NE_TB];
  // Draw-only occupancy, distinct from the serial FSM wait classes.
  bit measure_draw;
  int accepted_beats[MemPorts];
  int unsigned wr_left[MemPorts], wr_runs[MemPorts], wr_bytes[MemPorts], wr_splits[MemPorts];
  logic [63:0] wr_next[MemPorts];
  for (genvar m = 0; m < MemPorts; m++) begin : g_port_usage
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) accepted_beats[m] <= 0;
      else if (measure_draw && memv[m] && memr[m])
        accepted_beats[m] <= accepted_beats[m] + 1;
    end
    // Count accepted NR1 write beats, not cycles with valid held high.
    // A split is consecutive bursts on this port contiguous at a line edge.
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        wr_left[m] <= 0; wr_runs[m] <= 0; wr_bytes[m] <= 0; wr_splits[m] <= 0;
        wr_next[m] <= 0;
      end else if (measure_draw && m >= MpPorts && memv[m] && memr[m]) begin
        if (!memreq[m].we) $fatal(1,"read on ROP write port");
        wr_bytes[m] <= wr_bytes[m] + $countones(memreq[m].wstrb);
        if (wr_left[m] == 0) begin
          int unsigned len;
          len = memreq[m].beats < 2 ? 1 : int'(memreq[m].beats);
          if (wr_runs[m] != 0 && memreq[m].addr == wr_next[m] && memreq[m].addr[5:0] == 0)
            wr_splits[m] <= wr_splits[m] + 1;
          wr_next[m] <= memreq[m].addr + 64'(len)*8;
          wr_left[m] <= len - 1;
          wr_runs[m] <= wr_runs[m] + 1;
        end else wr_left[m] <= wr_left[m] - 1;
      end
    end
  end
  int fs_pending[NE_TB], drain_active[NE_TB], mp_stall[NE_TB];
  always @(posedge clk) begin
    if (scale_clear) begin
      for (int m = 0; m < MemPorts; m++)
        if (memv[m] && memr[m] && memreq[m].we) begin
          if (memreq[m].wstrb != 8'hff) $fatal(1, "partial clear beat");
          clear_beats++;
        end
    end
  end
  for (genvar p = 0; p < NE_TB; p++) begin : g_scale
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        fs_pending[p] <= 0;
        drain_active[p] <= 0;
        mp_stall[p] <= 0;
      end else if (measure_draw) begin
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.pend_v_q &&
            !dut.gen_on.g_pipe[p].i_rast.gen_on.fshd_q) fs_pending[p] <= fs_pending[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.drain_busy) drain_active[p] <= drain_active[p] + 1;
        if (dut.gen_on.mpv[p] && !dut.gen_on.mpr[p]) mp_stall[p] <= mp_stall[p] + 1;
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        queued_hits[p] <= 0;
        cast_ahead[p] <= 0;
        drain_pixels[p] <= 0;
        overlap[p] <= 0;
        dpipe_hits[p] <= 0;
        rcache_hits[p] <= 0;
        fsi_beats[p] <= 0;
        fsi_frags[p] <= 0;
        mp_blocked[p] <= 0;
        prim_blocked[p] <= 0;
        barrier_wait[p] <= 0;
      end else begin
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.take_quad &&
            dut.gen_on.g_pipe[p].i_rast.gen_on.slot_valid_q) queued_hits[p] <= queued_hits[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.cast_last) cast_ahead[p] <= cast_ahead[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.drain_write &&
            dut.gen_on.g_pipe[p].i_rast.gen_on.wc_pix_ready) drain_pixels[p] <= drain_pixels[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.drain_busy &&
            dut.gen_on.g_pipe[p].i_rast.gen_on.gen_cls.cls_w == 4'd7) overlap[p] <= overlap[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.dpipe_consume_w)
          dpipe_hits[p] <= dpipe_hits[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.rcache_a_take_w ||
            dut.gen_on.g_pipe[p].i_rast.gen_on.rcache_b_consume_w)
          rcache_hits[p] <= rcache_hits[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.wq_pop &&
            dut.gen_on.g_pipe[p].i_rast.gen_on.wq_fsi_q[0]) fsi_beats[p] <= fsi_beats[p] + 1;
        if (dut.gen_on.g_pipe[p].i_rast.gen_on.frag_done_fire_w) fsi_frags[p] <= fsi_frags[p] + 1;
        if (dut.gen_on.mpv[p] && !dut.gen_on.mpr[p]) mp_blocked[p] <= mp_blocked[p] + 1;
        if (dut.gen_on.fepv[p] && !dut.gen_on.fepr[p]) prim_blocked[p] <= prim_blocked[p] + 1;
        if (dut.gen_on.febd[p] && !dut.gen_on.feabd[p]) barrier_wait[p] <= barrier_wait[p] + 1;
      end
    end
  end

  task automatic run_scale(input int width);
    apu_rast_draw_t job;
    int bytes, active, pitch, dpipe_tot, hiz_rej_d;
    longint start_cycle, clear_cycles;
    if (!(width inside {32,64,128})) $fatal(1, "scale_width must be 32, 64 or 128");
    if (scale_constant && (scale_depth != 0 || scale_blend != 0 || scale_batches != 0))
      $fatal(1,"constant FS requires opaque scale");
    bytes = width * 32 * 4;
    // attachment row pitch = align(width*4,64); already 64-aligned for the
    // 32/64/128 widths so it reduces to width*4, but keep the general form.
    pitch = ((width * 4) + 63) & ~63;
    job = mk_clear();
    job.ca[0].w = 16'(width);
    job.ca[0].size = bytes;
    job.ca[0].layer_bytes = bytes;
    job.clear_color[3] = 32'h3f800000;
    clear_beats = 0;
    scale_clear = 1;
    start_cycle = cyc;
    do_work(job, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    clear_cycles = cyc - start_cycle;
    scale_clear = 0;
    if (fails || w_dpl.code != APU_SH_DONE_OK || clear_beats != bytes/8)
      $fatal(1, "clear beats=%0d expected=%0d code=%0d", clear_beats, bytes/8, w_dpl.code);
    for (int i = 0; i < bytes/4; i++)
      if (i_mem.apm[apw_i(FB + 4*i)] !== 32'hff000000) $fatal(1, "clear pixel %0d", i);

    if (scale_depth != 0) begin
      // ---- depth-bound benchmark (+scale_depth=1) ----------------------
      // Clear the D32_SFLOAT attachment to 1.0, then draw two overlapping
      // full-viewport triangles: front z=0.25 red, then back z=0.75 blue
      // with depth_test/write + LESS.  The nearer front triangle must win
      // every pixel (the back one is depth-rejected); HiZ/early-Z reject
      // counters and the depth-prefetch pipe hits are reported.
      // put_vert's `a` doubles as clip-z (Position.z = attr1.w) and the
      // colour alpha, so front alpha lands ~0.25 and back ~0.75 — the RGB
      // check below masks alpha out and only requires pure red.
      job = '{op: APU_RAST_OP_NONE, default: '0};
      job.op = APU_RAST_OP_CLEAR;
      job.da = '{base: DB, size: 32'(pitch*32), w: 16'(width), h: 16'd32,
                 fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
                 layers: 10'd1, itype: 2'd1, samples: 2'd0,
                 layer_bytes: 32'(pitch*32)};
      job.da_valid = 1'b1;
      job.clear_color[0] = 32'h3F800000;         // depth clear = 1.0
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK)
        $fatal(1, "dclear code=%0d", w_dpl.code);
      // snapshot the HiZ rejection counter (lives on g_pipe[0])
      hiz0 = int'(dut.gen_on.g_pipe[0].i_rast.gen_on.perf_hiz_rej_q);
      // shared depth-test descriptor for both draws
      job = mk_draw();
      job.fs_skip_coord = scale_skip_coord;
      job.ca[0].w = 16'(width);
      job.ca[0].size = bytes;
      job.ca[0].layer_bytes = bytes;
      job.sc_w = 16'(width);
      job.vp.w = width == 32 ? 32'h42000000 : width == 64 ? 32'h42800000 : 32'h43000000;
      job.da = '{base: DB, size: 32'(pitch*32), w: 16'(width), h: 16'd32,
                 fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
                 layers: 10'd1, itype: 2'd1, samples: 2'd0,
                 layer_bytes: 32'(pitch*32)};
      job.da_valid = 1'b1;
      job.depth_test = 1'b1; job.depth_write = 1'b1; job.depth_op = 3'd1; // LESS
      // front triangle z=0.25, red — covers the whole viewport
      put_vert(0, 32'hbf800000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3e800000);
      put_vert(1, 32'h40400000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3e800000);
      put_vert(2, 32'hbf800000, 32'h40400000, 32'h3f800000, 0, 0, 32'h3e800000);
      measure_draw = 1;
      start_cycle = cyc;
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK)
        $fatal(1, "front draw code=%0d", w_dpl.code);
      // back triangle z=0.75, blue — every fragment loses the LESS test
      put_vert(0, 32'hbf800000, 32'hbf800000, 0, 0, 32'h3f800000, 32'h3f400000);
      put_vert(1, 32'h40400000, 32'hbf800000, 0, 0, 32'h3f800000, 32'h3f400000);
      put_vert(2, 32'hbf800000, 32'h40400000, 0, 0, 32'h3f800000, 32'h3f400000);
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK)
        $fatal(1, "back draw code=%0d", w_dpl.code);
      // verify: every pixel kept the front red (RGB channels) and the
      // stored depth is the nearer 0.25 (< 0.5), never the back 0.75.
      for (int y = 0; y < 32; y++) begin
        for (int x = 0; x < width; x++) begin
          logic [31:0] pxw, dw;
          pxw = i_mem.apm[apw_i(FB + y*pitch + x*4)];
          if ((pxw & 32'h00FFFFFF) != 32'h000000FF)
            $fatal(1, "depth px(%0d,%0d)=%08x not front-red", x, y, pxw);
          dw = i_mem.apm[apw_i(DB + y*pitch + x*4)];
          if (int'(dw) >= int'(32'h3F000000))
            $fatal(1, "depth(%0d,%0d)=%08x not front(0.25)", x, y, dw);
        end
      end
      dpipe_tot = 0;
      for (int p = 0; p < NE_TB; p++) dpipe_tot += dpipe_hits[p];
      hiz_rej_d = int'(dut.gen_on.g_pipe[0].i_rast.gen_on.perf_hiz_rej_q) - hiz0;
      begin
        int rcache_tot = 0;
        for (int p = 0; p < NE_TB; p++) rcache_tot += rcache_hits[p];
        $display("DEPTH width=%0d dpipe_hits=%0d rcache_hits=%0d hiz_rej=%0d draw_cycles=%0d",
                 width, dpipe_tot, rcache_tot, hiz_rej_d, cyc - start_cycle);
      end
    end else if (scale_blend != 0) begin
      // ---- blend-bound benchmark (+scale_blend=1) ----------------------
      // Two overlapping alpha-blended full-viewport triangles:
      // 1) red (1,0,0,0.5) over black (0,0,0,1) -> (0.5, 0, 0, 0.75)
      // 2) green (0,1,0,0.5) over (0.5,0,0,0.75) -> (0.25, 0.5, 0, 0.875)
      job = mk_draw();
      job.fs_skip_coord = scale_skip_coord;
      job.ca[0].w = 16'(width);
      job.ca[0].size = bytes;
      job.ca[0].layer_bytes = bytes;
      job.sc_w = 16'(width);
      job.vp.w = width == 32 ? 32'h42000000 : width == 64 ? 32'h42800000 : 32'h43000000;
      job.blend[0].en    = 1'b1;
      job.blend[0].src_c = 5'd6; // SRC_ALPHA
      job.blend[0].dst_c = 5'd7; // ONE_MINUS_SRC_ALPHA
      job.blend[0].op_c  = 3'd0; // ADD
      job.blend[0].src_a = 5'd1; // ONE
      job.blend[0].dst_a = 5'd7; // ONE_MINUS_SRC_ALPHA
      job.blend[0].op_a  = 3'd0; // ADD
      job.blend[0].mask  = 4'hF;
      // tri 0: red alpha 0.5 + tri 1: green alpha 0.5 in one 6-vertex draw
      put_vert(0, 32'hbf800000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f000000);
      put_vert(1, 32'h40400000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f000000);
      put_vert(2, 32'hbf800000, 32'h40400000, 32'h3f800000, 0, 0, 32'h3f000000);
      put_vert(3, 32'hbf800000, 32'hbf800000, 0, 32'h3f800000, 0, 32'h3f000000);
      put_vert(4, 32'h40400000, 32'hbf800000, 0, 32'h3f800000, 0, 32'h3f000000);
      put_vert(5, 32'hbf800000, 32'h40400000, 0, 32'h3f800000, 0, 32'h3f000000);
      job.vertex_count = 6;
      measure_draw = 1;
      start_cycle = cyc;
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK)
        $fatal(1, "blend draw code=%0d", w_dpl.code);
      for (int i = 0; i < bytes/4; i++) begin
        logic [31:0] pxw = i_mem.apm[apw_i(FB + 4*i)];
        // R ~ 64 (0x3F..0x41), G ~ 128 (0x7F..0x81), B == 0
        if (pxw[7:0] < 8'h3E || pxw[7:0] > 8'h42 ||
            pxw[15:8] < 8'h7E || pxw[15:8] > 8'h82 ||
            pxw[23:16] != 8'h00)
          $fatal(1, "blend pixel %0d = %08x", i, pxw);
      end
      begin
        int rcache_tot = 0;
        for (int p = 0; p < NE_TB; p++) rcache_tot += rcache_hits[p];
        $display("BLEND width=%0d rcache_hits=%0d draw_cycles=%0d",
                 width, rcache_tot, cyc - start_cycle);
      end
    end else if (scale_batches != 0) begin
      // ---- multi-batch benchmark (+scale_batches=1) --------------------
      // 3 vertex batches (150 vertices = 50 triangles): batch 0 & 1 skew
      // small/medium triangles plus one full-screen triangle in batch 2 so
      // every pixel is covered and BatPipeEn overlaps batch setup/VS across
      // batch boundaries without S_BATSYNC peer stalls.
      for (int t = 0; t < 49; t++) begin
        put_vert(3*t + 0, 32'hbf800000, 32'hbf800000, 0, 32'h3f800000, 0, 32'h3f800000);
        put_vert(3*t + 1, 32'hbf000000, 32'hbf800000, 0, 32'h3f800000, 0, 32'h3f800000);
        put_vert(3*t + 2, 32'hbf800000, 32'hbf000000, 0, 32'h3f800000, 0, 32'h3f800000);
      end
      put_vert(147, 32'hbf800000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f800000);
      put_vert(148, 32'h40400000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f800000);
      put_vert(149, 32'hbf800000, 32'h40400000, 32'h3f800000, 0, 0, 32'h3f800000);
      job = mk_draw();
      job.fs_skip_coord = scale_skip_coord;
      job.ca[0].w = 16'(width);
      job.ca[0].size = bytes;
      job.ca[0].layer_bytes = bytes;
      job.sc_w = 16'(width);
      job.vp.w = width == 32 ? 32'h42000000 : width == 64 ? 32'h42800000 : 32'h43000000;
      job.vertex_count = 150;
      measure_draw = 1;
      start_cycle = cyc;
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK)
        $fatal(1, "batches draw code=%0d", w_dpl.code);
      for (int i = 0; i < bytes/4; i++)
        if (i_mem.apm[apw_i(FB + 4*i)] !== 32'hff0000ff) $fatal(1, "batches pixel %0d", i);
      begin
        int bar_tot = 0;
        for (int p = 0; p < RastPipes; p++) bar_tot += barrier_wait[p];
        $display("BATCHES width=%0d consumer_barrier_cyc=%0d geom_barrier_cyc=%0d draw_cycles=%0d",
                 width, bar_tot, barrier_wait[NE_TB-1], cyc - start_cycle);
      end
      if (scale_fault != 0) begin
        // Directed multi-batch FS-fault drain + clean recovery check:
        // arm one FS fault during a 3-batch draw, verify fault completion
        // without cluster deadlock, clear FB, and re-run the 3-batch draw.
        apu_rast_draw_t cjob;
        inject_fs_fault_arm = 1'b1;
        do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
        inject_fs_fault_arm = 1'b0;
        if (w_dpl.code != APU_SH_DONE_FAULT)
          $fatal(1, "expected multi-batch FS fault, got code=%0d", w_dpl.code);
        cjob = mk_clear();
        cjob.ca[0].w = 16'(width);
        cjob.ca[0].size = bytes;
        cjob.ca[0].layer_bytes = bytes;
        cjob.clear_color[3] = 32'h3f800000;
        do_work(cjob, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
        if (w_dpl.code != APU_SH_DONE_OK)
          $fatal(1, "post-fault clear code=%0d", w_dpl.code);
        do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
        if (w_dpl.code != APU_SH_DONE_OK)
          $fatal(1, "post-fault recovery draw code=%0d", w_dpl.code);
        for (int i = 0; i < bytes/4; i++)
          if (i_mem.apm[apw_i(FB + 4*i)] !== 32'hff0000ff)
            $fatal(1, "post-fault recovery pixel %0d", i);
        $display("BATCHES_FAULT_RECOVERY PASS pc=%04x", w_dpl.pc);
      end
    end else begin
      // One oversized triangle covers every pixel centre after clipping.
      put_vert(0, 32'hbf800000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f800000);
      put_vert(1, 32'h40400000, 32'hbf800000, 32'h3f800000, 0, 0, 32'h3f800000);
      put_vert(2, 32'hbf800000, 32'h40400000, 32'h3f800000, 0, 0, 32'h3f800000);
      job = mk_draw();
      job.fs_skip_coord = scale_skip_coord;
      if (scale_constant) job.fs_in_mask = '0;
      job.ca[0].w = 16'(width);
      job.ca[0].size = bytes;
      job.ca[0].layer_bytes = bytes;
      job.sc_w = 16'(width);
      job.vp.w = width == 32 ? 32'h42000000 : width == 64 ? 32'h42800000 : 32'h43000000;
      measure_draw = 1;
      start_cycle = cyc;
      do_work(job, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (fails || w_dpl.code != APU_SH_DONE_OK || qstat[95:64] != bytes/4)
        $fatal(1, "draw code=%0d coverage=%0d expected=%0d", w_dpl.code, qstat[95:64], bytes/4);
      for (int i = 0; i < bytes/4; i++)
        if (i_mem.apm[apw_i(FB + 4*i)] !== 32'hff0000ff) $fatal(1, "draw pixel %0d", i);
    end
    begin
      int beats = 0;
      int frags = 0;
      int words = scale_constant ? 0 : 2;
      if (!(scale_skip_coord && QuadPipeEn && InterpPipeEn && InterpFmaLanes >= 4)) words += 2;
      for (int p = 0; p < NE_TB; p++) begin
        beats += fsi_beats[p];
        frags += fsi_frags[p];
      end
      $display("FSI skip_coord=%0d fragments=%0d beats=%0d",scale_skip_coord,frags,beats);
      // beats/frag = varying vec4 (2, or 0 for the record-free constant FS)
      // + FragCoord (2, or 0 when skipped). A fault may interrupt a record.
      if (scale_fault == 0 && (frags == 0 || beats != frags * words))
        $fatal(1,"unexpected FS input traffic");
    end
    if (RopWcEn) begin
      int unsigned runs = 0, nbeats = 0, used = 0, splits = 0;
      for (int m = MpPorts; m < MemPorts; m++) begin
        if (wr_left[m] != 0) $fatal(1,"unfinished ROP write burst");
        runs += wr_runs[m]; nbeats += accepted_beats[m];
        used += wr_bytes[m]; splits += wr_splits[m];
      end
      $display("ROP_TRAFFIC runs=%0d beats=%0d bytes=%0d line_pairs=%0d",runs,nbeats,used,splits);
    end
    measure_draw = 0;
    for (int m = 0; m < MemPorts; m++) begin
      $display("DRAW_PORT id=%0d rop=%0d accepted=%0d", m, m >= MpPorts, accepted_beats[m]);
      if (GeomFeEn && MpPorts > 1 && MpPorts < RastPipes && m >= MpPorts &&
          !scale_depth && !scale_blend && !scale_batches && accepted_beats[m] == 0)
        $fatal(1, "idle grouped ROP port %0d", m - MpPorts);
    end
    active = 0;
    for (int p = 0; p < NE_TB; p++) begin
      show_writeback(p);
      $display("INTERP_PIPE id=%0d edges=%0d vary=%0d div_wait=%0d near_hits=%0d", p, edge_cycles[p], vary_cycles[p], div_wait[p], window_hits[p]);
      $display("DRAW_PIPE id=%0d setup=%0d scan=%0d interp=%0d depth=%0d fs_pending=%0d fswait=%0d merge=%0d drain=%0d mp_stall=%0d",
               p, cls_cyc[p][4], cls_cyc[p][6], cls_cyc[p][7], cls_cyc[p][8],
               fs_pending[p], cls_cyc[p][9], cls_cyc[p][10], drain_active[p], mp_stall[p]);
      if (cls_cyc[p][7] != 0) begin
        active++;
        if (QuadPipeEn && queued_hits[p] == 0) $fatal(1, "quad queue not engaged");
        if (InterpAheadEn && cast_ahead[p] == 0) $fatal(1, "ahead casts not engaged");
        if (RopPipeEn && (drain_pixels[p] == 0 || overlap[p] == 0))
          $fatal(1, "no concurrent ROP service");
        $display("STREAM_PIPE id=%0d queued=%0d ahead=%0d writes=%0d interp_overlap=%0d dpipe=%0d rcache=%0d",
                 p, queued_hits[p], cast_ahead[p], drain_pixels[p], overlap[p],
                 dpipe_hits[p], rcache_hits[p]);
      end
      $display("SCALE_PIPE id=%0d scan=%0d interp=%0d merge=%0d mp_block=%0d prim_block=%0d barrier=%0d",
               p, cls_cyc[p][6], cls_cyc[p][7], cls_cyc[p][10], mp_blocked[p], prim_blocked[p], barrier_wait[p]);
    end
    // A 32px-wide screen spans only two 16px tile columns (4 owners), but
    // four 8px columns under TileFineEn so every one of the 8 pipes owns work.
    if (active != ((width == 32 && RastPipes == 8 && !TileFineEn) ? 4 : RastPipes))
      $fatal(1, "unexpected number of pixel owners: %0d", active);
    $display("SCALE width=%0d height=32 pipes=%0d active=%0d clear_cycles=%0d draw_cycles=%0d",
             width, RastPipes, active, clear_cycles, cyc-start_cycle);
    if (scale_depth != 0)
      $display("PASS tb_g6lc_apu_rast depth checks=%0d", width*32*2);
    else
      $display("PASS tb_g6lc_apu_rast spatial checks=%0d", bytes/2);
  endtask

  initial begin
    rd = '{op: APU_RAST_OP_NONE, default: '0}; w_o = '0; w_v = 1'b0;
    // TP5 perf probe: +vscost=N adds N cycles per VS vertex (0 = stock
    // 1-vertex/cycle stub).  Read once; applies to every VS wave in the run.
    if (!$value$plusargs("vscost=%d", sh_vcost)) sh_vcost = 0;
    if ($test$plusargs("perf_cohort")) perf_cohort = 1'b1;
    // guard machinery unused in this bench — mark the arrays driven
    i_mem.guard_on = 1'b0;
    i_mem.guard_n = 0;
    for (int i = 0; i < i_mem.GUARD_MAX; i++) begin
      i_mem.guard_lo[i] = '0;
      i_mem.guard_hi[i] = '0;
    end
    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    repeat (4) @(posedge clk);

    if ($value$plusargs("scale_width=%d", scale_width)) begin
      if (!$value$plusargs("scale_depth=%d", scale_depth)) scale_depth = 0;
      if (!$value$plusargs("scale_blend=%d", scale_blend)) scale_blend = 0;
      if (!$value$plusargs("scale_batches=%d", scale_batches)) scale_batches = 0;
      if (!$value$plusargs("scale_fault=%d", scale_fault)) scale_fault = 0;
      scale_skip_coord = $test$plusargs("scale_skip_coord");
      scale_constant = $test$plusargs("scale_constant");
      run_scale(scale_width);
      $finish;
    end

    // ================= case 1: CLEAR =================
    cases++;
    d = mk_clear();
    // clear_color[0..3] = {r,g,b,a} = {0.25,0.5,0.75,1.0}
    d.clear_color[0] = 32'h3E800000;   // 0.25
    d.clear_color[1] = 32'h3F000000;   // 0.5
    d.clear_color[2] = 32'h3F400000;   // 0.75
    d.clear_color[3] = 32'h3F800000;   // 1.0
    c0 = cyc;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case1 code=%0d", w_dpl.code));
    ex = 32'hFFBF8040;                 // {a=255,b=191,g=128,r=64}
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (fbpx(x, y) != ex)
          fail($sformatf("case1 px(%0d,%0d)=%08x exp=%08x",
                         x, y, fbpx(x, y), ex));
      end

    // ================= case 2: front triangle =================
    cases++;
    // ndc positions -> screen 16.8 (exact fp32 math):
    //   v0 (-0.875,-0.875) -> (2,2)   red
    //   v1 (0.75,-0.625)   -> (28,6)  green
    //   v2 (-0.625,0.875)  -> (6,30)  blue
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    c0 = cyc;
    d = mk_draw();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    c2_cyc = int'(cyc - c0);
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case2 code=%0d", w_dpl.code));

    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        if (rpx == 32'hFFFF_FFFF) begin
          if (fbpx(x, y) != ex)
            fail($sformatf("case2 out px(%0d,%0d)=%08x expclr=%08x",
                           x, y, fbpx(x, y), ex));
        end else begin
          got = fbpx(x, y);
          for (int c = 0; c < 4; c++) begin
            automatic int dv = int'(got[8*c +: 8]) -
                               int'(rpx[8*c +: 8]);
            if (dv < -1 || dv > 1) begin
              mism++;
              if (mism <= 12)
                $display("case2 px(%0d,%0d)=%08x ref=%08x",
                         x, y, got, rpx);
            end
          end
        end
      end
    if (mism != 0)
      fail($sformatf("case2 %0d channel mismatches", mism));

    // ================= case 3: reversed winding ===================
    cases++;
    // same triangle with v1/v2 swapped -> back face, fully culled
    put_vert(1, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    put_vert(2, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    // fresh clear to a distinct color first
    d = mk_clear();
    d.clear_color[0] = 32'h3DCCCCCD;   // 0.1
    d.clear_color[1] = 32'h3DCCCCCD;
    d.clear_color[2] = 32'h3DCCCCCD;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    ex = {8'hFF, 8'($rtoi(255.0*0.1 + 0.5)),
          8'($rtoi(255.0*0.1 + 0.5)), 8'($rtoi(255.0*0.1 + 0.5))};
    d = mk_draw();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case3 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (fbpx(x, y) != ex)
          fail($sformatf("case3 px(%0d,%0d)=%08x expclr=%08x (culled)",
                         x, y, fbpx(x, y), ex));
      end

    // ============ case 3b: CCW front (varying-swap path) ============
    cases++;
    // same negative-shoelace geometry, now declared CCW-front: the
    // draw renders and S_PR_AREA swaps geom slots 1/2.  The post-swap
    // order equals case 2's winding, so its reference arrays hold; the
    // varying prefetch must follow the swap (G2c regression guard —
    // pre-swap records paired with post-swap weights exchanged the
    // green/blue contributions in the guest vkcmp oracle).
    d = mk_draw();
    d.front_ccw = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case3b code=%0d", w_dpl.code));
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        if (rpx == 32'hFFFF_FFFF) begin
          if (fbpx(x, y) != ex)
            fail($sformatf("case3b out px(%0d,%0d)=%08x expclr=%08x",
                           x, y, fbpx(x, y), ex));
        end else begin
          got = fbpx(x, y);
          for (int c = 0; c < 4; c++) begin
            automatic int dv = int'(got[8*c +: 8]) -
                               int'(rpx[8*c +: 8]);
            if (dv < -1 || dv > 1) begin
              mism++;
              if (mism <= 12)
                $display("case3b px(%0d,%0d)=%08x ref=%08x",
                         x, y, got, rpx);
            end
          end
        end
      end
    if (mism != 0)
      fail($sformatf("case3b %0d channel mismatches", mism));

    // ================= case 4: strip quad + scissor ===============
    cases++;
    // uniform-color quad: v0 TL, v1 TR, v2 BL, v3 BR covering
    // pixels 4..27; scissor (8,8,16,16)
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3E4CCCCD, 32'h3F19999A, 32'h3F666666, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3E4CCCCD, 32'h3F19999A, 32'h3F666666, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3E4CCCCD, 32'h3F19999A, 32'h3F666666, 32'h3F800000);
    put_vert(3, 32'h3F400000, 32'h3F400000,
                32'h3E4CCCCD, 32'h3F19999A, 32'h3F666666, 32'h3F800000);
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.topology = 8'd4;                 // TRIANGLE_STRIP
    d.vertex_count = 4;
    d.sc_x = 8; d.sc_y = 8; d.sc_w = 16; d.sc_h = 16;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case4 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic insc, inq;
        insc = (x >= 8 && x < 24 && y >= 8 && y < 24);
        inq  = (x >= 4 && x < 28 && y >= 4 && y < 28);
        checks++;
        got = fbpx(x, y);
        if (insc && inq) begin
          // uniform color (0.2,0.6,0.9,1.0) +-1 LSB
          for (int c = 0; c < 4; c++) begin
            automatic int rv =
              c == 0 ? 51 : c == 1 ? 153 : c == 2 ? 230 : 255;
            automatic int dv = int'(got[8*c +: 8]) - rv;
            if (dv < -1 || dv > 1)
              fail($sformatf("case4 px(%0d,%0d)=%08x exp~%08x",
                             x, y, got,
                             {8'd255, 8'd230, 8'd153, 8'd51}));
          end
        end else begin
          if (got != 32'hFF000000)
            fail($sformatf("case4 px(%0d,%0d)=%08x expclr=ff000000",
                           x, y, got));
        end
      end

    // ================= case 5: BGRA8_SRGB flat colour ============
    cases++;
    // fresh clear to opaque black
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // case-2 triangle, flat linear colour (0.5, 0.25, 0.4, 1.0)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_SRGB);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case5 code=%0d", w_dpl.code));
    // BGRA byte order: {a, r_srgb, g_srgb, b_srgb}
    ex = {8'hFF,
          APU_SRGB_ENC[f_u12(32'h3F000000)],
          APU_SRGB_ENC[f_u12(32'h3E800000)],
          APU_SRGB_ENC[f_u12(32'h3ECCCCCD)]};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'hFF000000)
            fail($sformatf("case5 out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case5 px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ================= case 6: alpha blend + RGB mask ============
    cases++;
    // clear (0.2,0.2,0.2,0.4) -> bytes {51,51,51,102}
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3EA3D70A;   // 0.32 -> byte 82... set below
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4  -> byte 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // flat src (1.0, 0.0, 0.0, 0.5); blend src*Sa + dst*(1-Sa),
    // alpha src*1 + dst*0 but writeMask RGB only -> dst alpha kept
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6 code=%0d", w_dpl.code));
    // inside: r=0.5*1.0+0.2*0.5=0.6->153, g=b=0.1->26, a kept=102
    // RGBA byte order: {a, b, g, r}
    ex = {8'd102, 8'd26, 8'd26, 8'd153};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case6 out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6 px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    if (!perf_cohort) begin
    // ============ case 6b: ONE_MINUS src factor (S_BL_F1B) ============
    cases++;
    // same clear (0.2,0.2,0.2,0.4) and same screen-space triangle as case6
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4 -> byte 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // flat src (1.0,0.0,0.0,0.25); colour src factor OM_SRC_ALPHA routes
    // RGB through S_BL_F1B with sf=1-srcA=0.75, dst SRC_ALPHA gives
    // df=srcA=0.25 -> rgb = src*0.75 + dst*0.25 = {0.80,0.05,0.05}.
    // srcA=0.25 (not 0.5) keeps OM vs non-OM factors numerically distinct
    // so a broken ONE_MINUS path cannot pass by coincidence. alpha blend
    // is masked off (mask RGB) so dst alpha byte 102 is kept.
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_OM_SRC_ALPHA,
                  dst_c: APU_RAST_BF_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6b code=%0d", w_dpl.code));
    // inside: r=1.0*0.75+0.2*0.25=0.80->204, g=b=0.0*0.75+0.2*0.25=0.05->13
    ex = {8'd102, 8'd13, 8'd13, 8'd204};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case6b out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6b px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6c: MIN blend op (S_BL_MM path) ============
    cases++;
    // same clear (0.2,0.2,0.2,0.4) and triangle as case6. op_c=MIN routes
    // RGB through S_BL_MM (combinational compare, factors ignored):
    // result=min(src,dst). src=(.125,.375,.75,.5) all dyadic-exact and
    // straddling dst=0.2 -> r=.125->32, g=.2->51, b=.2->51. MAX would give
    // (.2,.375,.75)->(51,96,191), a factor blend something else — strong
    // differentiator for the previously-untested S_BL_MM path. alpha goes
    // through the factor chain (op_a=ADD) but mask RGB keeps dst alpha.
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4 -> byte 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_MIN,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6c code=%0d", w_dpl.code));
    // inside: r=min(.125,.2)=.125->32, g=min(.375,.2)=.2->51, b=min(.75,.2)=.2->51
    ex = {8'd102, 8'd51, 8'd51, 8'd32};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case6c out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6c px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6d: SUBTRACT blend op (factor chain) ============
    cases++;
    // same clear/triangle/factors as case6 but op_c=SUBTRACT: the factor
    // chain runs (src_c=SRC_ALPHA sf=.5, dst_c=OM_SRC_ALPHA df=.5) and
    // S_BL_OP computes src*sf - dst*df = (src-dst)*.5 with fp_mod=1 —
    // exercises the subtract combine + operand order the ADD-only suite
    // never reached. src=(.75,.5,.4,.5): r=(.75-.2)*.5=.275->70,
    // g=(.5-.2)*.5=.15->38, b=(.4-.2)*.5=.1->26. alpha masked -> 102.
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4 -> byte 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F400000, 32'h3F000000, 32'h3ECCCCCD, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F400000, 32'h3F000000, 32'h3ECCCCCD, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F400000, 32'h3F000000, 32'h3ECCCCCD, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_SUBTRACT,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6d code=%0d", w_dpl.code));
    // inside: r=.275->70, g=.15->38, b=.1->26 (all within tol of dst=.2)
    ex = {8'd102, 8'd26, 8'd38, 8'd70};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case6d out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6d px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6e: MAX blend op (S_BL_MM other branch) ============
    cases++;
    // identical to case6c but op_c=MAX: result=max(src,dst) ->
    // r=max(.125,.2)=.2->51, g=max(.375,.2)=.375->96, b=max(.75,.2)=.75->191.
    // Covers the bop!=MIN arm of the S_BL_MM comparator select.
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4 -> byte 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3E000000, 32'h3EC00000, 32'h3F400000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_MAX,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6e code=%0d", w_dpl.code));
    // inside: r=.2->51, g=.375->96, b=.75->191
    ex = {8'd102, 8'd191, 8'd96, 8'd51};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case6e out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6e px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6f: REVERSE_SUBTRACT blend op ============
    cases++;
    // clear raised to 0.6 so dst-src stays positive. op_c=REVERSE_SUBTRACT
    // swaps S_BL_OP's operands: dst*df - src*sf = (dst-src)*.5 ->
    // r=(.6-.2)*.5=.2->51, g=(.6-.3)*.5=.15->38, b=(.6-.4)*.5=.1->26.
    // Last uncovered blend op; completes the op set (ADD/SUB/RSUB/MIN/MAX).
    d = mk_clear();
    d.clear_color[0] = 32'h3F19999A;   // 0.6
    d.clear_color[1] = 32'h3F19999A;
    d.clear_color[2] = 32'h3F19999A;
    d.clear_color[3] = 32'h3F000000;   // 0.5 -> byte 128
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3E4CCCCD, 32'h3E99999A, 32'h3ECCCCCD, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3E4CCCCD, 32'h3E99999A, 32'h3ECCCCCD, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3E4CCCCD, 32'h3E99999A, 32'h3ECCCCCD, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_REVERSE_SUBTRACT,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6f code=%0d", w_dpl.code));
    // inside: r=.2->51, g=.15->38, b=.1->26; outside keeps 0.6 clear
    ex = {8'd128, 8'd26, 8'd38, 8'd51};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h80999999)
            fail($sformatf("case6f out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6f px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6g: SRC_ALPHA_SATURATE factor ============
    cases++;
    // clear (0.2,0.2,0.2,0.5) -> dst.a=0.5 so omd3=1-dst.a=0.5; flat src
    // (1,0,0,0.75) -> src.a=0.75. src_c=SRC_ALPHA_SAT makes sf_rgb =
    // min(src.a, omd3)=min(.75,.5)=.5 (omd3 wins -> exercises the SAT
    // min, not just src.a). dst_c=ONE df=1 -> rgb=src*.5+dst*1:
    // r=1*.5+.2=0.7->~178, g=b=0*.5+.2=0.2->51. A broken decode using
    // src.a=.75 gives r=.95->242 — clearly distinct. alpha masked->128.
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3F000000;   // 0.5 -> byte 128
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F400000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F400000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F400000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA_SAT,
                  dst_c: APU_RAST_BF_ONE,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6g code=%0d", w_dpl.code));
    // inside: r=0.7->~178, g=b=0.2->51; outside keeps 0.2/0.5 clear
    ex = {8'd128, 8'd51, 8'd51, 8'd178};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h80333333)
            fail($sformatf("case6g out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6g px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 6h: CONST_COLOR blend factor ============
    cases++;
    // blend_const={.5,.25,.75,1} gives a DIFFERENT sf per RGB channel, so
    // a wrong blend_const[c] index shows up. src_c=CONST_COLOR ->
    // sf_rgb=blend_const[c]; dst_c=ZERO df=0 isolates src*const:
    // src=(1,.5,.25) -> r=1*.5=.5->128, g=.5*.25=.125->32, b=.25*.75=.1875->48.
    // clear black-ish, alpha .5 -> outside {a128,b26,g26,r26}; alpha masked.
    d = mk_clear();
    d.clear_color[0] = 32'h3DCCCCCD;   // 0.1
    d.clear_color[1] = 32'h3DCCCCCD;
    d.clear_color[2] = 32'h3DCCCCCD;
    d.clear_color[3] = 32'h3F000000;   // 0.5 -> byte 128
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h3F000000, 32'h3E800000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h3F000000, 32'h3E800000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h3F000000, 32'h3E800000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend_const[0] = 32'h3F000000;   // 0.5  -> sf_r
    d.blend_const[1] = 32'h3E800000;   // 0.25 -> sf_g
    d.blend_const[2] = 32'h3F400000;   // 0.75 -> sf_b
    d.blend_const[3] = 32'h3F800000;   // 1.0
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_CONST_COLOR,
                  dst_c: APU_RAST_BF_ZERO,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'h7,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case6h code=%0d", w_dpl.code));
    // inside: r=.5->128, g=.125->32, b=.1875->48; outside 0.1/0.5 clear
    ex = {8'd128, 8'd48, 8'd32, 8'd128};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h801A1A1A)
            fail($sformatf("case6h out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case6h px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end
    end

    // ================= case 7: D32 depth, two tris ===============
    cases++;
    // colour clear to opaque black
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // depth-only clear to 1.0
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case7 dclear code=%0d", w_dpl.code));
    // far tri: screen (2,2),(29,2),(2,29); colour (1,0,0,a=z=0.5)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1; // LESS
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case7 far code=%0d", w_dpl.code));
    // near tri: screen (6,6),(24,6),(6,24); colour (0,1,0,a=z=0.2)
    put_vert(0, 32'hBF200000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(1, 32'h3F000000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(2, 32'hBF200000, 32'h3F000000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    d.vertex_count = 3;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case7 near code=%0d", w_dpl.code));
    // directed samples: (10,10) inside both -> near green; (20,5) far
    // only; (28,28) neither. depth = z word (+-2 ulp on drawn frags).
    begin
      int sx[3] = '{10, 20, 28};
      int sy[3] = '{10, 5, 28};
      logic [31:0] sexp[3] = '{32'h3300FF00, 32'h800000FF,
                              32'hFF000000};
      logic [31:0] sdep[3] = '{32'h3E4CCCCD, 32'h3F000000,
                              32'h3F800000};
      for (int s = 0; s < 3; s++) begin
        checks += 2;
        got = fbpx(sx[s], sy[s]);
        if (px_bad(got, sexp[s], 2))
          fail($sformatf("case7 px(%0d,%0d)=%08x exp~%08x",
                         sx[s], sy[s], got, sexp[s]));
        got = dbpx(sx[s], sy[s]);
        begin
          automatic int dv = int'(got) - int'(sdep[s]);
          if (dv < -2 || dv > 2)
            fail($sformatf("case7 dep(%0d,%0d)=%08x exp~%08x",
                           sx[s], sy[s], got, sdep[s]));
        end
      end
    end

    // ================= case 8: indexed + instance-rate ===========
    cases++;
    // clear to opaque black
    d = mk_clear();
    d.clear_color[0] = 32'h0000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // vb0: 6 verts stride 8, RG32 pos; 0-1 decoys, 2-5 = the quad
    // ndc -0.75/0.75 -> screen 4/28
    apwr(VB +  0, 32'h00000000); apwr(VB +  4, 32'h00000000);
    apwr(VB +  8, 32'h00000000); apwr(VB + 12, 32'h00000000);
    apwr(VB + 16, 32'hBF400000); apwr(VB + 20, 32'hBF400000); // v2
    apwr(VB + 24, 32'h3F400000); apwr(VB + 28, 32'hBF400000); // v3
    apwr(VB + 32, 32'hBF400000); apwr(VB + 36, 32'h3F400000); // v4
    apwr(VB + 40, 32'h3F400000); apwr(VB + 44, 32'h3F400000); // v5
    // vb1 @ 0x30000: instance-rate colours, stride 16
    apwr(32'h30000 +  0, 32'h3F800000); apwr(32'h30000 +  4, 32'h00000000);
    apwr(32'h30000 +  8, 32'h00000000); apwr(32'h30000 + 12, 32'h3F800000);
    apwr(32'h30000 + 16, 32'h00000000); apwr(32'h30000 + 20, 32'h3F800000);
    apwr(32'h30000 + 24, 32'h00000000); apwr(32'h30000 + 28, 32'h3F800000);
    // ib @ 0x20000: u16 {0,1,2, 2,1,3}
    apwr(32'h20000 + 0, 32'h00010000);
    apwr(32'h20000 + 4, 32'h00020002);
    apwr(32'h20000 + 8, 32'h00030001);
    d = mk_draw();
    d.attr[0].binding = 2'd0; d.attr[0].fmt = APU_RAST_VF_RG32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].binding = 2'd1; d.attr[1].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[1].offset = 12'd0;
    d.vb_base[0] = VB;   d.vb_size[0] = 32'h1000; d.vb_stride[0] = 16'd8;
    d.vb_base[1] = 32'h30000; d.vb_size[1] = 32'h1000;
    d.vb_stride[1] = 16'd16;
    d.vb_rate = 4'b0010;                  // binding 1 = instance rate
    d.ib_type = 2'd1;                     // UINT16
    d.ib_base = 32'h20000; d.ib_size = 32'd12;
    d.first_index = 0; d.vertex_offset = 2;
    d.first_instance = 0;
    d.vertex_count = 6; d.instance_count = 2;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case8 code=%0d", w_dpl.code));
    // quad [4,28)x[4,28); instance 1 (green) overwrites instance 0
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic inq;
        inq = (x >= 4 && x < 28 && y >= 4 && y < 28);
        checks++;
        got = fbpx(x, y);
        if (inq) begin
          if (px_bad(got, 32'hFF00FF00, 1))
            fail($sformatf("case8 px(%0d,%0d)=%08x exp~ff00ff00",
                           x, y, got));
        end else if (got != 32'hFF000000)
          fail($sformatf("case8 out px(%0d,%0d)=%08x expclr", x, y, got));
      end

    // ================= case 9: clip space (w<0 + far plane) =======
    cases++;
    // clear to opaque black
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // clip-space vertices (pos4 layout {x,y,z,w}+{r,g,b,a}, 32 B
    // stride — sh_pos4 makes the stub emit loc0 as Position):
    //   v0 (0, 0, 0.5, 1)       inside
    //   v1 (2, 0.8, 0.25, -0.5) behind the camera: far/eps/guards out
    //   v2 (-0.5, 0.9, 2, 1)    past the far plane (z>w)
    // the far-plane cut emits i01 (ndc 2.0,0.8 -> scr 48,28.8) and
    // i20 (ndc -0.167,0.3 -> scr 13.3,20.8); eps/guard planes then
    // pass — final fan = one tri {i01, i20, v0}.
    apwr(VB +  0, 32'h00000000); apwr(VB +  4, 32'h00000000);
    apwr(VB +  8, 32'h3F000000); apwr(VB + 12, 32'h3F800000);
    apwr(VB + 16, 32'h3F800000); apwr(VB + 20, 32'h00000000);
    apwr(VB + 24, 32'h00000000); apwr(VB + 28, 32'h3F800000);
    apwr(VB + 32, 32'h40000000); apwr(VB + 36, 32'h3F4CCCCD);
    apwr(VB + 40, 32'h3E800000); apwr(VB + 44, 32'hBF000000);
    apwr(VB + 48, 32'h00000000); apwr(VB + 52, 32'h3F800000);
    apwr(VB + 56, 32'h00000000); apwr(VB + 60, 32'h3F800000);
    apwr(VB + 64, 32'hBF000000); apwr(VB + 68, 32'h3F666666);
    apwr(VB + 72, 32'h40000000); apwr(VB + 76, 32'h3F800000);
    apwr(VB + 80, 32'h00000000); apwr(VB + 84, 32'h00000000);
    apwr(VB + 88, 32'h3F800000); apwr(VB + 92, 32'h3F800000);
    sh_pos4 = 1'b1;
    d = mk_draw();
    d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[1].offset = 12'd16;
    d.vb_stride[0] = 16'd32;
    clip_arm = 1'b1; clip_fpop = 0;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    clip_arm = 1'b0;
    sh_pos4 = 1'b0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case9 code=%0d", w_dpl.code));
    // double-precision clip+raster coverage reference
    c9clip('{0.0, 0.0, 0.5, 1.0},
           '{2.0, 0.8, 0.25, -0.5},
           '{-0.5, 0.9, 2.0, 1.0});
    begin
      int nedge = 0, nstr = 0, ngot = 0, nref = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          automatic bit rc = c9cov(x, y);
          automatic bit gc = (fbpx(x, y) != 32'hFF000000);
          checks++;
          if (rc) nref++;
          if (gc) ngot++;
          if (gc != rc) begin
            if (c9nced(x, y)) begin
              nedge++;
              if (nedge <= 12)
                $display("case9 clip-edge px(%0d,%0d) got=%0d ref=%0d",
                         x, y, gc, rc);
            end else begin
              nstr++;
              fail($sformatf("case9 strict px(%0d,%0d) got=%0d ref=%0d",
                             x, y, gc, rc));
            end
          end
        end
      checks++;
      if (nedge > 32*32/50)
        fail($sformatf("case9 %0d clip-edge mismatches (>2%%)", nedge));
      $display("RAST_INFO case9 cov_got=%0d cov_ref=%0d clipverts=%0d edge_mism=%0d strict_mism=%0d clip_fpop=%0d",
               ngot, nref, dut.gen_on.g_pipe[FEP].i_rast.gen_on.cpn_q, nedge, nstr, clip_fpop);
    end

    // ================= case 10: thin tri (partial quads) ==========
    cases++;
    // ~1-px-wide sliver: every covered 2x2 block is partially
    // covered, so helper lanes exist throughout; exact coverage means
    // they never reach the ROP.
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // screen (8,2) (9.5,2) (8.5,30); flat (0.6,0.2,0.8,1.0)
    put_vert(0, 32'hBF000000, 32'hBF600000,
                32'h3F19999A, 32'h3E4CCCCD, 32'h3F4CCCCD, 32'h3F800000);
    put_vert(1, 32'hBED00000, 32'hBF600000,
                32'h3F19999A, 32'h3E4CCCCD, 32'h3F4CCCCD, 32'h3F800000);
    put_vert(2, 32'hBEF00000, 32'h3F600000,
                32'h3F19999A, 32'h3E4CCCCD, 32'h3F4CCCCD, 32'h3F800000);
    ref_xi = '{2048, 2432, 2176}; ref_yi = '{512, 512, 7680};
    ref_col[0] = '{0.6, 0.2, 0.8, 1.0};
    ref_col[1] = '{0.6, 0.2, 0.8, 1.0};
    ref_col[2] = '{0.6, 0.2, 0.8, 1.0};
    d = mk_draw();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case10 code=%0d", w_dpl.code));
    begin
      int ncov10 = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (ref_px(x, y) == 32'hFFFF_FFFF) begin
            if (got != 32'hFF000000)
              fail($sformatf("case10 helper/out px(%0d,%0d)=%08x expclr",
                             x, y, got));
          end else begin
            ncov10++;
            if (px_bad(got, 32'hFFCC3399, 1))
              fail($sformatf("case10 px(%0d,%0d)=%08x exp~ffcc3399",
                             x, y, got));
          end
        end
      $display("RAST_INFO case10 cov=%0d", ncov10);
    end

    // ================= case 11: full-RGBA alpha blend ============
    cases++;
    // vkcmp blend_layers shape: SRC_ALPHA/ONE_MINUS_SRC_ALPHA on both
    // colour and alpha, ADD, mask 0xF — dst alpha participates in the
    // blend and is overwritten (case 6 kept it via RGB-only mask)
    // clear (0.2,0.2,0.2,0.4) -> bytes {51,51,51,102}
    d = mk_clear();
    d.clear_color[0] = 32'h3E4CCCCD;
    d.clear_color[1] = 32'h3E4CCCCD;
    d.clear_color[2] = 32'h3E4CCCCD;
    d.clear_color[3] = 32'h3ECCCCCD;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // flat src (1.0, 0.0, 0.0, 0.5); a = 0.5*0.5 + 0.4*0.5 = 0.45 -> 115
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    // same screen-space triangle as case 6 — ref_xi/ref_yi still hold
    // case 10's sliver without this
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_SRC_ALPHA,
                  dst_a: APU_RAST_BF_OM_SRC_ALPHA,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case11 code=%0d", w_dpl.code));
    // inside: r=0.6->153, g=b=0.1->26, a=0.45->~115 (RGBA {a,b,g,r})
    ex = {8'd115, 8'd26, 8'd26, 8'd153};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h66333333)
            fail($sformatf("case11 out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 2))
          fail($sformatf("case11 px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ============ case 12: FS slot-8 discard checkerboard =========
    cases++;
    // clear to opaque mid-grey; then a big covering triangle whose FS
    // stub writes slot8 word1 = ((px/8)+(py/8))&1 — discarded pixels
    // must keep the clear colour.  fs_late routes the fragment through
    // the ROP slot-8 read even with no depth attachment.
    d = mk_clear();
    d.clear_color[0] = 32'h3F000000;   // 0.5 -> 128
    d.clear_color[1] = 32'h3F000000;
    d.clear_color[2] = 32'h3F000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // cover the whole 32x32 target: clip tri (-1.5,-1.5),(2.5,-1.5),
    // (-1.5,2.5) -> screen (-8,-8),(56,-8),(-8,56)
    put_vert(0, 32'hBFC00000, 32'hBFC00000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h40200000, 32'hBFC00000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBFC00000, 32'h40200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    sh_f8 = 1;
    if ($test$plusargs("dbg_f8")) dbg_f8 = 1'b1;
    d = mk_draw();
    d.fs_late = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0; dbg_f8 = 1'b0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case12 code=%0d", w_dpl.code));
    // kept pixels are flat red (1.0,0,0,1) -> FF0000FF in {a,b,g,r};
    // the hypotenuse x+y=48 leaves the bottom-right corner uncovered
    // (pixel centre covered iff px+py <= 47) — those stay clear grey.
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (x + y > 47 || (((x >> 3) + (y >> 3)) & 1) != 0) begin
          if (got != 32'hFF808080)
            fail($sformatf("case12 keep-clr px(%0d,%0d)=%08x expclr",
                           x, y, got));
        end else if (px_bad(got, 32'hFF0000FF, 1))
          fail($sformatf("case12 px(%0d,%0d)=%08x exp~FF0000FF",
                         x, y, got));
      end

    // ============ case 13: FragDepth late-Z ========================
    // three passes over the same geometry:
    //  A normal draw lays depth 0.5 / red.
    //  B (fs_late, fs_fdepth): interpolated z = 0.4 passes an early-Z
    //    LESS test but the written FragDepth 0.7 fails vs 0.5 — colour
    //    and depth must both stay at A's values.  A negative capture
    //    with fs_late forced 0 first documents the hazard: B's z wins
    //    early-Z and the pixel wrongly turns green (checked, not
    //    failed).
    //  C (fs_late, fs_fdepth): written FragDepth 0.3 passes — colour
    //    turns blue and depth reads 0.3.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // A: red, interpolated z = 0.5 (attr1.w steers Position.z)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case13 A code=%0d", w_dpl.code));
    // B-negative: fs_late forced 0 — interpolated z 0.4 beats 0.5,
    // FragDepth 0.7 is ignored: pixel goes green, depth 0.4.  This is
    // the observable hazard late-Z exists to prevent.
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    sh_f8 = 2; sh_f8z = 32'h3F333333;   // FragDepth 0.7 (ignored here)
    d.vertex_count = 3;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case13 Bneg code=%0d", w_dpl.code));
    begin
      automatic int nbad = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++)
          if (ref_px(x, y) != 32'hFFFF_FFFF) begin
            checks += 2;
            // negative arm MUST show the wrong result: green, z=0.3;
            // a pixel still holding A's red(0.5) = 0x800000FF means
            // the hazard is absent
            if (fbpx(x, y) == 32'h800000FF &&
                int'(dbpx(x, y)) - int'(32'h3F000000) > -2 &&
                int'(dbpx(x, y)) - int'(32'h3F000000) < 2)
              nbad++;
          end
      checks++;
      if (nbad == 0)
        $display("case13 negative-capture: fs_late=0 draw wrongly won on every covered px — hazard confirmed");
      else
        $display("case13 negative-capture: %0d covered px kept A values — fs_late=0 hazard absent!", nbad);
    end
    // re-establish A
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case13 A2 code=%0d", w_dpl.code));
    // B-positive: same draw with fs_late+fs_fdepth — FragDepth 0.7
    // fails LESS vs 0.5: colour stays red, depth stays 0.5
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    sh_f8 = 2; sh_f8z = 32'h3F333333;
    d.vertex_count = 3;
    d.fs_late = 1'b1; d.fs_fdepth = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case13 B code=%0d", w_dpl.code));
    // B must have been fully suppressed: A's flat red (1,0,0,0.5) =
    // 0x800000FF and depth 0.5 everywhere covered
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++)
        if (ref_px(x, y) != 32'hFFFF_FFFF) begin
          checks += 2;
          got = fbpx(x, y);
          if (px_bad(got, 32'h800000FF, 1))
            fail($sformatf("case13B px(%0d,%0d)=%08x exp 800000FF",
                           x, y, got));
          got = dbpx(x, y);
          begin
            automatic int dv = int'(got) - int'(32'h3F000000);
            if (dv < -2 || dv > 2)
              fail($sformatf("case13B dep(%0d,%0d)=%08x exp~3F000000",
                             x, y, got));
          end
        end
    // C: FragDepth 0.3 passes — blue wins, depth 0.3
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3E99999A);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3E99999A);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3E99999A);
    sh_f8 = 2; sh_f8z = 32'h3E99999A;   // FragDepth 0.3
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case13 C code=%0d", w_dpl.code));
    // after B+C: covered pixels show C's blue (a=0.3 -> byte 0x4D)
    // and depth 0.3; the B pass proved suppression by leaving A's
    // state in place for C to beat.  (C's FragDepth 0.3 < 0.5 passes.)
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++)
        if (ref_px(x, y) != 32'hFFFF_FFFF) begin
          checks += 2;
          got = fbpx(x, y);
          if (px_bad(got, 32'h4DFF0000, 2))   // C's blue a=0.3
            fail($sformatf("case13 px(%0d,%0d)=%08x exp 4DFF0000",
                           x, y, got));
          got = dbpx(x, y);
          begin
            automatic int dv = int'(got) - int'(32'h3E99999A);
            if (dv < -2 || dv > 2)
              fail($sformatf("case13 dep(%0d,%0d)=%08x exp~3E99999A",
                             x, y, got));
          end
        end

    // ============ case 14: FS batch merge (A1.3) ==============
    // Two same-facing triangles in one draw must share FS batches
    // (batch count drops vs. the separate-draw baseline) and render
    // pixel-identically to that baseline (the pre-merge semantics);
    // a mixed-facing pair must still split at the facing boundary
    // with distinct imm[3].0 bits.
    cases++;
    // tri A = case-2 geometry (front, red/green/blue corners)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    // tri B same winding handedness (positive shoelace = front under
    // front_ccw=0), cyan-ish, lower-right: ndc (0.125,0.125),
    // (0.875,0.25), (0.25,0.875) -> px (18,18),(30,20),(20,30)
    put_vert(3, 32'h3E000000, 32'h3E000000,
                32'h00000000, 32'h3F800000, 32'h3F800000, 32'h3F800000);
    put_vert(4, 32'h3F600000, 32'h3E800000,
                32'h3F000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(5, 32'h3E800000, 32'h3F600000,
                32'h3F800000, 32'h3E800000, 32'h3E800000, 32'h3F800000);
    // baseline: clear, then A and B as separate draws — every prim
    // boundary flushes (pre-merge semantics)
    d = mk_clear();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    fs_batches = 0; fs_frontm = '0;
    d = mk_draw();
    d.vertex_count = 3;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case14 A code=%0d", w_dpl.code));
    nb_a = fs_batches;
    fs_batches = 0;
    d.vb_base[0] = VB + 3 * 24;   // B alone
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case14 B code=%0d", w_dpl.code));
    nb_b = fs_batches;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++)
        fbsnap[y * 32 + x] = fbpx(x, y);
    // merged: one draw, vertex_count=6 — same-facing prims share
    // batches, so the batch count drops below nb_a + nb_b (the two
    // partial tails fold together)
    d = mk_clear();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    fs_batches = 0; fs_frontm = '0;
    d = mk_draw();
    d.vertex_count = 6;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case14 merged code=%0d", w_dpl.code));
    checks++;
    if (fs_batches >= nb_a + nb_b || fs_batches == 0)
      fail($sformatf("case14 same-facing fs_batches=%0d exp < %0d",
                     fs_batches, nb_a + nb_b));
    checks++;
    if (fs_frontm != 2'b10)
      fail($sformatf("case14 merged fs_frontm=%b exp 10",
                     fs_frontm));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (fbpx(x, y) != fbsnap[y * 32 + x])
          fail($sformatf("case14 merged px(%0d,%0d)=%08x exp %08x",
                         x, y, fbpx(x, y), fbsnap[y * 32 + x]));
      end
    // mixed-facing: B reversed winding (back face), cull off —
    // must split into two batches with both FrontFacing bits seen
    put_vert(4, 32'h3E800000, 32'h3F600000,
                32'h3F000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(5, 32'h3F600000, 32'h3E800000,
                32'h3F800000, 32'h3E800000, 32'h3E800000, 32'h3F800000);
    d = mk_clear();
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    fs_batches = 0; fs_frontm = '0;
    d = mk_draw();
    d.vertex_count = 6; d.cull = 2'b00;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case14 mixed code=%0d", w_dpl.code));
    checks++;
    // no cross-facing merge: the batch count must be the same as
    // two separate draws
    if (fs_batches != nb_a + nb_b)
      fail($sformatf("case14 mixed fs_batches=%0d exp %0d",
                     fs_batches, nb_a + nb_b));
    checks++;
    if (fs_frontm != 2'b11)
      fail($sformatf("case14 mixed fs_frontm=%b exp 11",
                     fs_frontm));

    // ================= case 15: indexed restart ===================
    // Triangle list 0,1,2, 0xFFFF, 3,4,5.  Without restart the
    // sentinel consumes a slot and triangle B is not (3,4,5).
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'hBE800000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'hBE800000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(3, 32'h3E800000, 32'hBF400000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(4, 32'h3F400000, 32'hBF400000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(5, 32'h3E800000, 32'hBE800000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    apwr(32'h20000 + 0, 32'h00010000);
    apwr(32'h20000 + 4, 32'hFFFF0002);
    apwr(32'h20000 + 8, 32'h00040003);
    apwr(32'h20000 + 12, 32'h00000005);
    d = mk_draw();
    d.ib_type = 2'd1;
    d.ib_base = 32'h20000;
    d.ib_size = 32'd14;
    d.first_index = 0;
    d.vertex_offset = 0;
    d.vertex_count = 7;
    d.restart = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case15 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(6, 6);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case15 A px(6,6)=%08x", got));
    checks++;
    got = fbpx(22, 6);
    if (px_bad(got, 32'hFF00FF00, 8))
      fail($sformatf("case15 B px(22,6)=%08x", got));
    checks++;
    got = fbpx(16, 20);
    if (got != 32'hFF000000)
      fail($sformatf("case15 gap px(16,20)=%08x", got));

    // ================= case 16: horizontal line list =============
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // NDC (-0.75,-0.5) -> (4,8), (-0.25,-0.5) -> (12,8)
    put_vert(0, 32'hBF400000, 32'hBF000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'hBE800000, 32'hBF000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.topology = 8'd1;
    d.vertex_count = 2;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case16 code=%0d", w_dpl.code));
    for (int x = 0; x < 32; x++) begin
      checks++;
      got = fbpx(x, 8);
      if (x >= 4 && x <= 12) begin
        if (px_bad(got, 32'hFF0000FF, 8))
          fail($sformatf("case16 px(%0d,8)=%08x", x, got));
      end else if (got != 32'hFF000000)
        fail($sformatf("case16 out px(%0d,8)=%08x", x, got));
      checks++;
      got = fbpx(x, 7);
      if (got != 32'hFF000000)
        fail($sformatf("case16 above px(%0d,7)=%08x", x, got));
    end

    // ================= case 17: point list =======================
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // NDC (0,0) -> (16,16) red, (0.5,0) -> (24,16) green
    put_vert(0, 32'h00000000, 32'h00000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F000000, 32'h00000000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.topology = 8'd0;
    d.vertex_count = 2;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case17 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(16, 16);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case17 red px(16,16)=%08x", got));
    checks++;
    got = fbpx(24, 16);
    if (px_bad(got, 32'hFF00FF00, 8))
      fail($sformatf("case17 green px(24,16)=%08x", got));
    checks++;
    got = fbpx(20, 16);
    if (got != 32'hFF000000)
      fail($sformatf("case17 gap px(20,16)=%08x", got));

    // ================= case 18: constant depth bias =============
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // z = alpha = 0.5, constant bias +0.25, no clamp -> 0.75
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.depth_bias_en = 1'b1;
    d.depth_bias_const = 32'h3E800000; // 0.25
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case18 code=%0d", w_dpl.code));
    checks++;
    got = dbpx(4, 4);
    if (got != 32'h3F400000)
      fail($sformatf("case18 depth=%08x exp 3f400000", got));
    // clamp 0.125 with constant 0.25 -> depth 0.625
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.depth_bias_en = 1'b1;
    d.depth_bias_const = 32'h3E800000;
    d.depth_bias_clamp = 32'h3E000000; // 0.125
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = dbpx(4, 4);
    if (got != 32'h3F200000)
      fail($sformatf("case18 clamp depth=%08x exp 3f200000", got));

    // ================= case 19: depth-bias slope =================
    // screen (2,2,z=0), (18,2,z=1), (2,18,z=0).  Max edge slope
    // is 1/16.  Pixel (4,4) center barycentric z is 0.15625, plus
    // the slope is 0.21875.
    cases++;
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000);
    put_vert(1, 32'h3E000000, 32'hBF600000,
                32'h00000000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3E000000,
                32'h00000000, 32'h00000000, 32'h00000000, 32'h00000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.depth_bias_en = 1'b1;
    d.depth_bias_slope = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case19 code=%0d", w_dpl.code));
    checks++;
    got = dbpx(4, 4);
    if (got != 32'h3E600000)
      fail($sformatf("case19 depth=%08x exp 3e600000", got));

    // ================= case 20: depth clamp ======================
    // Clip z = -1 would be near-clipped.  Clamp keeps the triangle
    // and writes viewport minDepth.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'hBF800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'hBF800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'hBF800000);
    d = mk_draw();
    d.vp.minz = 32'h3E4CCCCD; // 0.2
    d.vp.maxz = 32'h3F4CCCCD; // 0.8
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.depth_clamp = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case20 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (got == 32'hFF000000)
      fail("case20 triangle was clipped");
    checks++;
    got = dbpx(4, 4);
    if (got != 32'h3E4CCCCD)
      fail($sformatf("case20 depth=%08x exp minz", got));

    // ================= case 21: D24S8 stencil ====================
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D24_UNORM_S8_UINT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    checks++;
    got = dbpx(4, 4);
    if (got != 32'h00FFFFFF)
      fail($sformatf("case21 clear=%08x", got));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D24_UNORM_S8_UINT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.stencil_en = 1'b1;
    d.stencil_cmp = 3'd7;          // ALWAYS
    d.stencil_pass = 3'd2;         // REPLACE
    d.stencil_ref = 8'd1;
    d.stencil_cmp_mask = 8'hFF;
    d.stencil_wr_mask = 8'hFF;
    d.stencil_cmp_b = 3'd7;
    d.stencil_pass_b = 3'd2;
    d.stencil_ref_b = 8'd1;
    d.stencil_cmp_mask_b = 8'hFF;
    d.stencil_wr_mask_b = 8'hFF;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got == 32'hFF000000)
      fail("case21 first draw wrote no colour");
    // ref 2 does not match the stored 1, so colour and stencil stay
    d.stencil_cmp = 3'd2;          // EQUAL
    d.stencil_ref = 8'd2;
    d.stencil_fail = 3'd0;         // KEEP
    d.stencil_cmp_b = 3'd2;
    d.stencil_ref_b = 8'd2;
    d.stencil_fail_b = 3'd0;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (fbpx(4, 4) != got)
      fail($sformatf("case21 colour changed %08x -> %08x", got, fbpx(4, 4)));
    checks++;
    got = dbpx(4, 4);
    if (got[31:24] != 8'd1)
      fail($sformatf("case21 stencil=%02x", got[31:24]));

    // ================= case 22: R8_UNORM colour ==================
    // One red byte expands to (1, 0, 0, 1).
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h000000FF);
    apwr(VB + 1*24 + 8, 32'h000000FF);
    apwr(VB + 2*24 + 8, 32'h000000FF);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_R8_UNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case22 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case22 px(4,4)=%08x", got));

    // ================= case 23: RG16_SFLOAT colour ==============
    // Half 1.0, 0.0 expands to (1, 0, 0, 1).
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h00003C00);
    apwr(VB + 1*24 + 8, 32'h00003C00);
    apwr(VB + 2*24 + 8, 32'h00003C00);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RG16_SFLOAT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case23 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case23 px(4,4)=%08x", got));

    // ================= case 24: R8_SNORM colour =================
    // Signed byte 127 is +1.  The pixel is red.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h0000007F);
    apwr(VB + 1*24 + 8, 32'h0000007F);
    apwr(VB + 2*24 + 8, 32'h0000007F);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_R8_SNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case24 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case24 px(4,4)=%08x", got));

    // ================= case 25: R16_UNORM colour ================
    // Unsigned 65535 is +1.  The pixel is red.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h0000FFFF);
    apwr(VB + 1*24 + 8, 32'h0000FFFF);
    apwr(VB + 2*24 + 8, 32'h0000FFFF);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_R16_UNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case25 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case25 px(4,4)=%08x", got));

    // ================= case 26: R16_SNORM colour ================
    // Signed 32767 is +1.  The pixel is red.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h00007FFF);
    apwr(VB + 1*24 + 8, 32'h00007FFF);
    apwr(VB + 2*24 + 8, 32'h00007FFF);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_R16_SNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case26 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case26 px(4,4)=%08x", got));

    // ================= case 27: RGBA32_UINT colour ==============
    // The bits of float (1, 0, 0, 1) are copied, not scaled.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RGBA32_UINT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case27 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case27 px(4,4)=%08x", got));

    // ================= case 28: polygon mode line ==============
    // The triangle outline is drawn.  An interior pixel stays clear.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.poly_mode = 2'd1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case28 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(10, 2);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case28 edge px(10,2)=%08x", got));
    checks++;
    got = fbpx(10, 8);
    if (got != 32'hFF000000)
      fail($sformatf("case28 interior px(10,8)=%08x", got));

    // ================= case 29: polygon mode point ============
    // One pixel at each vertex, in that vertex's colour.  The edge
    // and the interior stay clear.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    d = mk_draw();
    d.poly_mode = 2'd2;          // VkPolygonMode POINT
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case29 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(2, 2);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case29 v0 px(2,2)=%08x", got));
    checks++;
    got = fbpx(29, 2);
    if (px_bad(got, 32'hFF00FF00, 8))
      fail($sformatf("case29 v1 px(29,2)=%08x", got));
    checks++;
    got = fbpx(2, 29);
    if (px_bad(got, 32'hFFFF0000, 8))
      fail($sformatf("case29 v2 px(2,29)=%08x", got));
    checks++;
    got = fbpx(10, 2);
    if (got != 32'hFF000000)
      fail($sformatf("case29 edge px(10,2)=%08x", got));
    checks++;
    got = fbpx(10, 8);
    if (got != 32'hFF000000)
      fail($sformatf("case29 interior px(10,8)=%08x", got));

    // ================= case 31: RGB8_SNORM =======================
    // 127, 0, 0 expands to (1, 0, 0, 1).
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h0000007F);
    apwr(VB + 1*24 + 8, 32'h0000007F);
    apwr(VB + 2*24 + 8, 32'h0000007F);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RGB8_SNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case31 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case31 px(4,4)=%08x", got));

    // ================= case 32: RGB16_UNORM ======================
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    for (int i = 0; i < 3; i++) begin
      apwr(VB + i*24 + 8, 32'h0000FFFF);
      apwr(VB + i*24 + 12, 32'h00000000);
    end
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RGB16_UNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case32 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case32 px(4,4)=%08x", got));

    // ================= case 33: RGB16_SNORM ======================
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    for (int i = 0; i < 3; i++) begin
      apwr(VB + i*24 + 8, 32'h00007FFF);
      apwr(VB + i*24 + 12, 32'h00000000);
    end
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RGB16_SNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case33 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case33 px(4,4)=%08x", got));

    // ================= case 34: RGB16_SFLOAT =====================
    // Three halves.  The missing alpha is float 1.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    for (int i = 0; i < 3; i++) begin
      apwr(VB + i*24 + 8, 32'h00003C00);
      apwr(VB + i*24 + 12, 32'h00000000);
    end
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_RGB16_SFLOAT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case34 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case34 px(4,4)=%08x", got));

    // ================= case 35: 8/16-bit integer gather =========
    // The words land in VS-in as zero- or sign-extended integers.
    // A missing alpha is the integer 1.
    cases++;
    put_vert(0, 32'h00000000, 32'h00000000, 0, 0, 0, 0);
    apwr(VB + 8, 32'h000000AB);
    d = mk_draw();
    d.topology = 8'd0;
    d.vertex_count = 1;
    d.attr[1].fmt = APU_RAST_VF_R8_UINT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case35 u8 code=%0d", w_dpl.code));
    checks++;
    if (vsin(16) != 32'h000000AB || vsin(20) != 32'h0 ||
        vsin(24) != 32'h0 || vsin(28) != 32'h1)
      fail($sformatf("case35 u8 %08x %08x %08x %08x",
                     vsin(16), vsin(20), vsin(24), vsin(28)));
    apwr(VB + 8, 32'h00000080);
    d.attr[1].fmt = APU_RAST_VF_R8_SINT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (vsin(16) != 32'hFFFFFF80 || vsin(28) != 32'h1)
      fail($sformatf("case35 s8 %08x %08x", vsin(16), vsin(28)));
    apwr(VB + 8, 32'h00EFCDAB);
    d.attr[1].fmt = APU_RAST_VF_RGB8_UINT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (vsin(16) != 32'h000000AB || vsin(20) != 32'h000000CD ||
        vsin(24) != 32'h000000EF || vsin(28) != 32'h1)
      fail($sformatf("case35 rgb8 %08x %08x %08x %08x",
                     vsin(16), vsin(20), vsin(24), vsin(28)));
    apwr(VB + 8, 32'h0002FFFF);
    apwr(VB + 12, 32'h7FFF8000);
    d.attr[1].fmt = APU_RAST_VF_RGBA16_SINT;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (vsin(16) != 32'hFFFFFFFF || vsin(20) != 32'h00000002 ||
        vsin(24) != 32'hFFFF8000 || vsin(28) != 32'h00007FFF)
      fail($sformatf("case35 rgba16 %08x %08x %08x %08x",
                     vsin(16), vsin(20), vsin(24), vsin(28)));

    // ================= case 36: rasterizer discard ==============
    // The vertex shader runs.  The triangle does not touch colour.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.rast_discard = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case36 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF000000)
      fail($sformatf("case36 px(4,4)=%08x", got));
    checks++;
    if (vsin(0) != 32'hBF600000)
      fail($sformatf("case36 vs x=%08x", vsin(0)));

    // ================= case 37: logic op ========================
    // Destination is red.  The source is green.  Logic op replaces
    // blending and the write mask still applies.
    cases++;
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    d = mk_clear();
    d.clear_color[0] = 32'h3F800000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd6;             // XOR
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case37 xor code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'h0000FFFF)
      fail($sformatf("case37 xor px=%08x", got));
    d = mk_clear();
    d.clear_color[0] = 32'h3F800000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd1;             // AND
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF000000)
      fail($sformatf("case37 and px=%08x", got));
    d = mk_clear();
    d.clear_color[0] = 32'h3F800000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd5;             // NO_OP
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF0000FF)
      fail($sformatf("case37 nop px=%08x", got));
    d = mk_clear();
    d.clear_color[0] = 32'h3F800000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd3;             // COPY
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF00FF00)
      fail($sformatf("case37 copy px=%08x", got));
    d = mk_clear();
    d.clear_color[0] = 32'h3F800000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd6;
    d.blend[0].mask = 4'h7;        // RGB, keep alpha
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF00FFFF)
      fail($sformatf("case37 mask px=%08x", got));

    // ================= case 38: depth bounds ====================
    // Window z is 0.5.  [0.25, 0.75] keeps the pixel.  [0.9, 1]
    // drops it.  Depth test and write are off.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F000000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_bounds_en = 1'b1;
    d.depth_bounds_min = 32'h3E800000;   // 0.25
    d.depth_bounds_max = 32'h3F400000;   // 0.75
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case38 in code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    // Alpha is the same 0.5 that steers window z.
    if (got != 32'h800000FF)
      fail($sformatf("case38 in px=%08x", got));
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_bounds_en = 1'b1;
    d.depth_bounds_min = 32'h3F666666;   // 0.9
    d.depth_bounds_max = 32'h3F800000;   // 1.0
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    got = fbpx(4, 4);
    if (got != 32'hFF000000)
      fail($sformatf("case38 out px=%08x", got));

    // ================= case 39: line clip across w = 0 =========
    // One end is in front of the camera and one is behind.  The
    // visible end is the origin.  A fully-behind segment draws
    // nothing.  A point behind the camera draws nothing.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // (0,0,0,1) red -> (0,0,0,-1)
    apwr(VB +  0, 32'h00000000); apwr(VB +  4, 32'h00000000);
    apwr(VB +  8, 32'h00000000); apwr(VB + 12, 32'h3F800000);
    apwr(VB + 16, 32'h3F800000); apwr(VB + 20, 32'h00000000);
    apwr(VB + 24, 32'h00000000); apwr(VB + 28, 32'h3F800000);
    apwr(VB + 32, 32'h00000000); apwr(VB + 36, 32'h00000000);
    apwr(VB + 40, 32'h00000000); apwr(VB + 44, 32'hBF800000);
    apwr(VB + 48, 32'h3F800000); apwr(VB + 52, 32'h00000000);
    apwr(VB + 56, 32'h00000000); apwr(VB + 60, 32'h3F800000);
    sh_pos4 = 1'b1;
    d = mk_draw();
    d.topology = 8'd1;
    d.vertex_count = 2;
    d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].offset = 12'd16;
    d.vb_stride[0] = 16'd32;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_pos4 = 1'b0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case39 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(16, 16);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case39 px(16,16)=%08x", got));
    checks++;
    got = fbpx(20, 16);
    if (got != 32'hFF000000)
      fail($sformatf("case39 px(20,16)=%08x", got));
    // both ends behind
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    apwr(VB + 12, 32'hBF800000);
    apwr(VB + 44, 32'hC0000000);
    sh_pos4 = 1'b1;
    d = mk_draw();
    d.topology = 8'd1;
    d.vertex_count = 2;
    d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].offset = 12'd16;
    d.vb_stride[0] = 16'd32;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_pos4 = 1'b0;
    checks++;
    got = fbpx(16, 16);
    if (got != 32'hFF000000)
      fail($sformatf("case39 behind px=%08x", got));
    // point behind the camera
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    apwr(VB +  0, 32'h00000000); apwr(VB +  4, 32'h00000000);
    apwr(VB +  8, 32'h00000000); apwr(VB + 12, 32'hBF800000);
    apwr(VB + 16, 32'h3F800000); apwr(VB + 20, 32'h00000000);
    apwr(VB + 24, 32'h00000000); apwr(VB + 28, 32'h3F800000);
    sh_pos4 = 1'b1;
    d = mk_draw();
    d.topology = 8'd0;
    d.vertex_count = 1;
    d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].offset = 12'd16;
    d.vb_stride[0] = 16'd32;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_pos4 = 1'b0;
    checks++;
    got = fbpx(16, 16);
    if (got != 32'hFF000000)
      fail($sformatf("case39 point px=%08x", got));

    // ================= case 40: RG8_UNORM points, stride 2 ======
    // CTS memory.pipeline_barrier.*_vertex_buffer_stride_2 shape:
    // POINT_LIST, position = RG8_UNORM at stride 2 (two bytes per
    // vertex, so vertices share a 32-bit word), colour on binding 1.
    // UNORM 136/255 -> NDC 0.5333 -> fb 24.53 (pixel 24);
    // 200/255 -> 0.7843 -> fb 28.55 (pixel 28): both near a pixel
    // centre, so rounding conventions agree on the covered pixel.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // word = {v1.y, v1.x, v0.y, v0.x}: v0 = (136,136), v1 = (200,136)
    apwr(VB + 0, {8'd136, 8'd200, 8'd136, 8'd136});
    // binding 1, stride 16: v0 red, v1 green
    apwr(VB + 32'h800 +  0, 32'h3F800000); apwr(VB + 32'h800 +  4, 32'h0);
    apwr(VB + 32'h800 +  8, 32'h0);        apwr(VB + 32'h800 + 12, 32'h3F800000);
    apwr(VB + 32'h800 + 16, 32'h0);        apwr(VB + 32'h800 + 20, 32'h3F800000);
    apwr(VB + 32'h800 + 24, 32'h0);        apwr(VB + 32'h800 + 28, 32'h3F800000);
    d = mk_draw();
    d.topology = 8'd0;
    d.vertex_count = 2;
    d.attr[0].fmt = APU_RAST_VF_RG8_UNORM;
    d.attr[0].offset = 12'd0;
    d.attr[1].binding = 2'd1;
    d.attr[1].offset = 12'd0;
    d.vb_stride[0] = 16'd2;
    d.vb_base[1] = VB + 32'h800; d.vb_size[1] = 32'h1000;
    d.vb_stride[1] = 16'd16;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case40 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(24, 24);
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case40 v0 px(24,24)=%08x", got));
    checks++;
    got = fbpx(28, 24);
    if (px_bad(got, 32'hFF00FF00, 8))
      fail($sformatf("case40 v1 px(28,24)=%08x", got));
    checks++;
    got = fbpx(26, 24);
    if (got != 32'hFF000000)
      fail($sformatf("case40 gap px(26,24)=%08x", got));

    // ================= case 41: list draws > one vertex batch =====
    // POINT_LIST 130 vertices (63+63+4) and LINE_LIST 130 (62+62+6):
    // list topologies batch; before, any non-TRIANGLE_LIST draw over
    // 63 vertices was refused UNSUPPORTED (CTS pipeline_barrier draws
    // 512..524288 points).  Vertex i sits at pixel (i % 32, i / 32 * 2)
    // for points; every point must land, including the last batch.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    for (int i = 0; i < 130; i++) begin
      // NDC = (px + 0.5) / 16 - 1 for a 32-px target
      real nx, ny;
      nx = (real'(i % 32) + 0.5) / 16.0 - 1.0;
      ny = (real'((i / 32) * 2) + 0.5) / 16.0 - 1.0;
      put_vert(i, f2s(nx), f2s(ny),
               32'h3F800000, 32'h3F800000, 32'h3F800000, 32'h3F800000);
    end
    d = mk_draw();
    d.topology = 8'd0;
    d.vertex_count = 130;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case41 points code=%0d", w_dpl.code));
    foreach (PT41[k]) begin
      checks++;
      got = fbpx(PT41[k] % 32, (PT41[k] / 32) * 2);
      if (px_bad(got, 32'hFFFFFFFF, 8))
        fail($sformatf("case41 point %0d px=%08x", PT41[k], got));
    end
    // line list: same vertices, pairs (2k, 2k+1) — horizontal 1-px
    // segments; 130 vertices = 65 lines across three batches
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.topology = 8'd1;
    d.vertex_count = 130;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case41 lines code=%0d", w_dpl.code));
    // the last line (vertices 128,129) lies in the third batch
    checks++;
    got = fbpx(0, 8);
    if (px_bad(got, 32'hFFFFFFFF, 8))
      fail($sformatf("case41 last line px(0,8)=%08x", got));

    // ================= case 42: R8G8B8A8_UINT colour attachment (T3) =====
    // (a) a clear with VkClearColorValue.uint32 keeps each channel's low
    //     8 bits (0x133 -> 0x33) — no fp conversion;
    // (b) a point draw: the integer output bits land as their low bytes.
    //     The colour words are normal floats (0x3F8000nn) so the stub
    //     pipeline's x1.0 varying path is exact; only the low byte counts;
    // (c) blendEnable on an integer attachment is refused UNSUPPORTED
    //     before any write (pixel keeps the (b) value).
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8B8A8_UINT);
    d.clear_color[0] = 32'h00000011;
    d.clear_color[1] = 32'h00000022;
    d.clear_color[2] = 32'h00000133;
    d.clear_color[3] = 32'h00000044;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case42 uint clear code=%0d", w_dpl.code));
    checks++;
    got = fbpx(7, 9);
    if (got !== 32'h44332211)
      fail($sformatf("case42 uint clear px=%08x exp 44332211", got));
    // channel words 0x3F7FFFnn: low byte nn, and as floats just below
    // 1.0 — the stub VS routes colour alpha into Position.z, so a word
    // above 1.0 would depth-clip the point (z outside [0,1])
    put_vert(0, f2s((3.0 + 0.5) / 16.0 - 1.0), f2s((5.0 + 0.5) / 16.0 - 1.0),
             32'h3F7FFFA1, 32'h3F7FFFB2, 32'h3F7FFFC3, 32'h3F7FFFD4);
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8B8A8_UINT);
    d.topology = 8'd0;
    d.vertex_count = 1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case42 uint draw code=%0d", w_dpl.code));
    checks++;
    got = fbpx(3, 5);
    if (got !== 32'hD4C3B2A1)
      fail($sformatf("case42 uint point px=%08x exp d4c3b2a1", got));
    checks++;
    got = fbpx(7, 9);
    if (got !== 32'h44332211)
      fail($sformatf("case42 uint neighbour px=%08x exp 44332211", got));
    put_vert(0, f2s((3.0 + 0.5) / 16.0 - 1.0), f2s((5.0 + 0.5) / 16.0 - 1.0),
             32'h3F7FFF01, 32'h3F7FFF01, 32'h3F7FFF01, 32'h3F7FFF01);
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8B8A8_UINT);
    d.topology = 8'd0;
    d.vertex_count = 1;
    d.blend[0].en = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_UNSUPPORTED)
      fail($sformatf("case42 uint+blend code=%0d exp UNSUPPORTED",
                     w_dpl.code));
    checks++;
    got = fbpx(3, 5);
    if (got !== 32'hD4C3B2A1)
      fail($sformatf("case42 refused blend wrote px=%08x", got));

    if (!perf_cohort) begin
    // ================= case 43: late-Z slope bias is per-primitive ======
    // Two same-facing triangles merge into one FS batch unless the
    // slope_bias_late flush splits them.  A is flat (constant Position.z
    // -> slope 0), B is z-tilted (slope > 0); fs_late + FragDepth routes
    // depth through the late-Z bias.  Without the flush both fragments
    // take the LAST primitive's slope, so A's depth picks up B's slope
    // term and differs from FragDepth.  With the flush A keeps slope 0:
    // its biased depth is exactly FragDepth.
    cases++;
    d = mk_clear();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;   // depth clear 1.0
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // A (flat): screen (2,4),(14,4),(2,28); every Position.z = 0.5.
    put_vert(0, f2s(2.0/16.0-1.0), f2s(4.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3F000000);
    put_vert(1, f2s(14.0/16.0-1.0), f2s(4.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3F000000);
    put_vert(2, f2s(2.0/16.0-1.0), f2s(28.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3F000000);
    // B (tilted): screen (18,4),(30,4),(18,28); Position.z = 0.25,0.75,0.5.
    put_vert(3, f2s(18.0/16.0-1.0), f2s(4.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3E800000);
    put_vert(4, f2s(30.0/16.0-1.0), f2s(4.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3F400000);
    put_vert(5, f2s(18.0/16.0-1.0), f2s(28.0/16.0-1.0),
             32'h3F000000, 32'h3F000000, 32'h3F000000, 32'h3F000000);
    sh_f8 = 2; sh_f8z = 32'h3F000000;   // FragDepth 0.5 for every fragment
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    d.depth_bias_en = 1'b1;
    d.depth_bias_slope = 32'h3F800000;  // slopeFactor 1.0
    d.fs_late = 1'b1; d.fs_fdepth = 1'b1;
    d.vertex_count = 6;                 // two triangles, one draw
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case43 code=%0d", w_dpl.code));
    checks++;
    // A is flat -> slope 0 -> biased depth == FragDepth 0.5 exactly.
    // Under the merged-batch bug A would carry B's slope and differ.
    got = dbpx(6, 10);
    if (got != 32'h3F000000)
      fail($sformatf("case43 flat-tri depth=%08x exp 3f000000 (slope leak)", got));
    // B is tilted -> nonzero slope term -> depth differs from FragDepth.
    got = dbpx(22, 10);
    if (got == 32'h3F000000)
      fail($sformatf("case43 tilted-tri depth=%08x exp slope-biased != 3f000000", got));

    // ================= case 44: TP5 vertex-cache reuse ================
    // Multi-batch indexed draw that produces REAL cache hits.  The
    // scatter-v1 fill is deferred to post-VS, so a repeated index inside
    // one gather batch always misses; hits need a LATER batch of the SAME
    // draw (vt_gen persists across batches).  66 triangle-list indices =
    // {0,1,2}x22: batch0 takes indices 0..62 (63 vtx, all miss -> fills
    // cache for resolved 0,1,2), batch1 takes 63..65 = {0,1,2} -> all HIT.
    // instance_count==1 + pure stub VS -> reuse_en at VtxCacheEntries>0.
    // Uniform red + coverage/exterior checks: a wrong hit slot/entry
    // corrupts the batch-1 triangle's position and breaks coverage.
    // At VtxCacheEntries=0 the whole draw is dormant and must agree.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // right triangle TL,TR,BL at NDC +/-0.75, uniform opaque red
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    // ib @ 0x20000: 66 x u16 = {0,1,2} repeating (idx j = j%3).
    // u32 word i packs {idx[2i+1], idx[2i]} in the low/high u16.
    for (int i = 0; i < 33; i++)
      apwr(32'h20000 + i*4, {16'((2*i+1) % 3), 16'((2*i) % 3)});
    d = mk_draw();
    d.ib_type = 2'd1;                     // UINT16
    d.ib_base = 32'h20000; d.ib_size = 32'd132;
    d.first_index = 0; d.vertex_offset = 0;
    d.vertex_count = 66; d.instance_count = 1;
    if(!scratch_valid || scratch_base!==vsin_base) $fatal(1,"wrong exported producer scratch");
    if(VtxCacheEntries>=3) for(int k=0;k<3;k++) begin
      apwr(scratch_base+32'h20000+k*168,2*k+1);
      apwr(scratch_base+32'h20000+k*168+4,32'({dut.gen_on.g_pipe[FEP].i_rast.gen_on.vt_gen+31'd1,1'b0}));
    end
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case44 code=%0d", w_dpl.code));
    if(VtxCacheEntries>=3 && (vs_inv!=63 || vtx_writes!=63*21 || vtx_reads!=3*21))
      $fatal(1,"case44 reuse vs=%0d write=%0d read=%0d",vs_inv,vtx_writes,vtx_reads);
    if(VtxCacheEntries==0 && (vs_inv!=66 || vtx_writes!=0 || vtx_reads!=0))
      $fatal(1,"case44 bypass");
    $display("VERTEX entries=%0d vs=%0d writes=%0d reads=%0d",VtxCacheEntries,vs_inv,vtx_writes,vtx_reads);
    // interior of the triangle (x+y small) -> opaque red
    for (int i = 0; i < 2; i++) begin
      automatic int px = (i == 0) ? 8 : 10;
      automatic int py = (i == 0) ? 8 : 10;
      checks++;
      got = fbpx(px, py);
      if (px_bad(got, 32'hFF0000FF, 8))
        fail($sformatf("case44 in px(%0d,%0d)=%08x exp~ff0000ff", px, py, got));
    end
    // outside the triangle hypotenuse -> clear
    for (int i = 0; i < 2; i++) begin
      automatic int px = (i == 0) ? 28 : 30;
      automatic int py = (i == 0) ? 28 : 30;
      checks++;
      got = fbpx(px, py);
      if (got != 32'hFF000000)
        fail($sformatf("case44 out px(%0d,%0d)=%08x expclr", px, py, got));
    end

    // ================= case 45: TP5 cross-draw generation ==============
    // Two draws share the SAME resolved indices {0,1,2} but the vb data
    // is overwritten between them (T1 red top-left -> T2 blue
    // bottom-right).  The cache tag is generation-scoped: draw2 must MISS
    // draw1's entries and shade the NEW vertices.  If vt_gen failed to
    // invalidate, draw2 would hit the stale T1 records and paint the
    // top-left triangle again, leaving bottom-right clear -> the blue
    // check fails.  Only meaningful at VtxCacheEntries>0; dormant at =0.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // draw1: T1 red top-left triangle {TL,TR,BL}
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    apwr(32'h20000 + 0, 32'h00010000);   // u16 {0,1}
    apwr(32'h20000 + 4, 32'h00000002);   // u16 {2}
    d = mk_draw();
    d.ib_type = 2'd1;
    d.ib_base = 32'h20000; d.ib_size = 32'd6;
    d.first_index = 0; d.vertex_offset = 0;
    d.vertex_count = 3; d.instance_count = 1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case45 d1 code=%0d", w_dpl.code));
    if(vs_inv!=3) $fatal(1,"case45 stale hit");
    // overwrite vb with T2 blue bottom-right triangle {TR,BR,BL}
    put_vert(0, 32'h3F400000, 32'hBF400000,   // TR pos, blue
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'h3F400000,   // BR pos, blue
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,   // BL pos, blue
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    // draw2: same indices -> must miss (new generation) and shade T2
    d = mk_draw();
    d.ib_type = 2'd1;
    d.ib_base = 32'h20000; d.ib_size = 32'd6;
    d.first_index = 0; d.vertex_offset = 0;
    d.vertex_count = 3; d.instance_count = 1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case45 d2 code=%0d", w_dpl.code));
    if(vs_inv!=3) $fatal(1,"case45 stale hit");
    checks++;
    got = fbpx(24, 24);                      // bottom-right interior
    if (px_bad(got, 32'hFFFF0000, 8))        // opaque blue
      fail($sformatf("case45 T2 px(24,24)=%08x exp~ffff0000 (stale-hit?)", got));
    checks++;
    got = fbpx(8, 8);                        // top-left interior stays red
    if (px_bad(got, 32'hFF0000FF, 8))
      fail($sformatf("case45 T1 px(8,8)=%08x exp~ff0000ff", got));

    // ================= case 46: TP5 vertex-reuse perf probe ==========
    // High-reuse indexed draw for the =0/=256 cycle+invocation capture.
    // A SMALL triangle (screen legs ~8px -> ~32px coverage) is used so the
    // raster/fragment cost stays tiny while the VERTEX path still sees a
    // large index stream: identical vertex-path behaviour (index slots ->
    // VS invocations / cache hits) but ~16x less per-tri pixel work than
    // case44's full-FB triangle.  indexCount=630 = {0,1,2}x210 -> 10 vertex
    // batches of 63.  Deferred fill means batch0's 63 slots all miss; the
    // cache then holds resolved {0,1,2}, so batches1..9 are all HITS and
    // the VS wave is skipped.  Expect ia_vtx ~=63 at =256 vs ~630 at =0.
    // Coverage is a single small triangle repeated -> identical pixels.
    // (indexCount kept modest: the rast pipeline's per-triangle setup/
    // merge/scan cost is several thousand cycles regardless of triangle
    // size, so the draw must stay well under the 4M-cycle do_work bound
    // without dominating the suite's total cycle count.)
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // screen (8,8),(16,8),(8,16) -> NDC (-0.5,-0.5),(0,-0.5),(-0.5,0); the
    // hypotenuse is x+y=24 in screen px, interior is x+y<24.
    put_vert(0, 32'hBF000000, 32'hBF000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h00000000, 32'hBF000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF000000, 32'h00000000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    // ib @ 0x20000: 630 x u16 = {0,1,2} repeating (idx j = j%3).
    // u32 word i packs {idx[2i+1], idx[2i]} in the low/high u16.
    for (int i = 0; i < 315; i++)
      apwr(32'h20000 + i*4, {16'((2*i+1) % 3), 16'((2*i) % 3)});
    d = mk_draw();
    d.ib_type = 2'd1;                     // UINT16
    d.ib_base = 32'h20000; d.ib_size = 32'd1260;
    d.first_index = 0; d.vertex_offset = 0;
    d.vertex_count = 630; d.instance_count = 1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_INDEXED_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case46 code=%0d", w_dpl.code));
    // identical small triangle repeated: interior red (x+y<24), exterior
    // clear.  px(10,10):21<24 in; px(14,14):29>24 out.
    for (int i = 0; i < 2; i++) begin
      automatic int px = (i == 0) ? 10 : 9;
      automatic int py = (i == 0) ? 10 : 9;
      checks++;
      got = fbpx(px, py);
      if (px_bad(got, 32'hFF0000FF, 8))
        fail($sformatf("case46 in px(%0d,%0d)=%08x exp~ff0000ff", px, py, got));
    end
    for (int i = 0; i < 2; i++) begin
      automatic int px = (i == 0) ? 14 : 16;
      automatic int py = (i == 0) ? 14 : 16;
      checks++;
      got = fbpx(px, py);
      if (got != 32'hFF000000)
        fail($sformatf("case46 out px(%0d,%0d)=%08x expclr", px, py, got));
    end

    // ================= case 47: MRT two attachments ================
    // ca_valid=3 -> the ROP iterates at_q=0,1: ca[0]=FB R8G8B8A8 gets
    // the interpolated loc0 vertex colours (same triangle/ref as case
    // 2), ca[1]=FB2 B8G8R8A8 gets the FS's constant loc1 cyan.  FB2 is
    // pre-filled with a sentinel so uncovered pixels prove the second
    // attachment's write is coverage-correct, and the BGRA byte order
    // proves the per-attachment format decode is re-selected per at_q.
    cases++;
    // clear FB (ca[0]) to opaque black; FB2 keeps its sentinel fill.
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    ex = 32'hFF000000;                 // {a=255,b=0,g=0,r=0}
    // sentinel-fill the whole FB2 image (32x32x4 = 1024 words)
    for (int i = 0; i < 1024; i++)
      apwr(FB2 + i*4, 32'h12345678);
    // case-2 triangle + reference colours (identical coverage)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    d = mk_draw();
    d.ca_valid = 4'h3;                          // ca[0] + ca[1]
    d.ca[1] = '{base: FB2, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case47 code=%0d", w_dpl.code));
    // loc1 cyan {0,1,1,1} on B8G8R8A8 -> bytes {B=255,G=255,R=0,A=255}
    // -> packed word 0xFF00FFFF.
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        if (rpx == 32'hFFFF_FFFF) begin
          // outside: FB keeps clear, FB2 keeps sentinel
          if (fbpx(x, y) != ex)
            fail($sformatf("case47 ca0 out px(%0d,%0d)=%08x expclr=%08x",
                           x, y, fbpx(x, y), ex));
          if (fb2px(x, y) != 32'h12345678)
            fail($sformatf("case47 ca1 out px(%0d,%0d)=%08x expsent",
                           x, y, fb2px(x, y)));
        end else begin
          // inside: FB = interpolated loc0 (same tolerance as case2),
          // FB2 = constant loc1 cyan in BGRA order
          got = fbpx(x, y);
          for (int c = 0; c < 4; c++) begin
            automatic int dv = int'(got[8*c +: 8]) -
                               int'(rpx[8*c +: 8]);
            if (dv < -1 || dv > 1) begin
              mism++;
              if (mism <= 12)
                $display("case47 ca0 px(%0d,%0d)=%08x ref=%08x",
                         x, y, got, rpx);
            end
          end
          checks++;
          if (fb2px(x, y) != 32'hFF00FFFF)
            fail($sformatf("case47 ca1 in px(%0d,%0d)=%08x exp=ff00ffff",
                           x, y, fb2px(x, y)));
        end
      end
    if (mism != 0)
      fail($sformatf("case47 %0d ca0 channel mismatches", mism));

    // ================= case 48: MRT + per-attachment blend =========
    // Same two-attachment draw, but now blend[1].en with op MIN on
    // ca[1] only (blend[0] stays disabled).  This exercises the
    // blend[at_q] index under at_q=1 — case47 left both attachments
    // non-blend, so a blend[0]-for-all bug would slip through.  FB2 is
    // pre-filled with dst {r1,g1,b0,a1} (BGRA word 0xFFFFFF00); the
    // loc1 cyan src {0,1,1,1} MINs to {0,1,0,1} -> 0xFF00FF00 inside,
    // while a wrongly-unblended ca[1] would leave plain cyan 0xFF00FFFF.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    ex = 32'hFF000000;
    // FB2 dst prefill: B8G8R8A8 bytes {B=0,G=255,R=255,A=255} = 0xFFFFFF00
    for (int i = 0; i < 1024; i++)
      apwr(FB2 + i*4, 32'hFFFFFF00);
    d = mk_draw();
    d.ca_valid = 4'h3;
    d.ca[1] = '{base: FB2, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    // blend[1]: MIN on colour and alpha (S_BL_MM ignores factors, so
    // src/dst factor fields are don't-care but left at legal 0=ZERO).
    d.blend[1].en = 1'b1;
    d.blend[1].op_c = 3'd3;  // MIN
    d.blend[1].op_a = 3'd3;  // MIN
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case48 code=%0d", w_dpl.code));
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        if (rpx == 32'hFFFF_FFFF) begin
          if (fbpx(x, y) != ex)
            fail($sformatf("case48 ca0 out px(%0d,%0d)=%08x expclr",
                           x, y, fbpx(x, y)));
          if (fb2px(x, y) != 32'hFFFFFF00)
            fail($sformatf("case48 ca1 out px(%0d,%0d)=%08x expdst",
                           x, y, fb2px(x, y)));
        end else begin
          // ca[0] still the plain interpolated loc0 write
          got = fbpx(x, y);
          for (int c = 0; c < 4; c++) begin
            automatic int dv = int'(got[8*c +: 8]) -
                               int'(rpx[8*c +: 8]);
            if (dv < -1 || dv > 1) begin
              mism++;
              if (mism <= 12)
                $display("case48 ca0 px(%0d,%0d)=%08x ref=%08x",
                         x, y, got, rpx);
            end
          end
          checks++;
          // ca[1] = min(loc1 cyan {0,1,1,1}, dst {1,1,0,1}) = {0,1,0,1}
          if (fb2px(x, y) != 32'hFF00FF00)
            fail($sformatf("case48 ca1 in px(%0d,%0d)=%08x exp=ff00ff00",
                           x, y, fb2px(x, y)));
        end
      end
    if (mism != 0)
      fail($sformatf("case48 %0d ca0 channel mismatches", mism));

    // ================= case 49: sparse ca_valid skip ==============
    // ca_valid=4'b0010 -> ONLY ca[1] is valid.  The ROP must skip
    // at_q=0 (no ca[0] write -> FB keeps its clear), process at_q=1
    // (loc1 cyan -> FB2), then skip at_q=2,3.  Cases 47/48 used the
    // contiguous mask 4'b0011 so the !ca_valid[at_q] skip branch was
    // never exercised.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    ex = 32'hFF000000;
    for (int i = 0; i < 1024; i++)
      apwr(FB2 + i*4, 32'h12345678);
    d = mk_draw();
    d.ca_valid = 4'b0010;                        // ca[1] only
    d.ca[1] = '{base: FB2, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case49 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        // ca[0] invalid -> FB untouched everywhere (clear inside AND
        // out — the draw must not write attachment 0 at all)
        if (fbpx(x, y) != ex)
          fail($sformatf("case49 ca0 px(%0d,%0d)=%08x expclr(untouched)",
                         x, y, fbpx(x, y)));
        if (rpx == 32'hFFFF_FFFF) begin
          if (fb2px(x, y) != 32'h12345678)
            fail($sformatf("case49 ca1 out px(%0d,%0d)=%08x expsent",
                           x, y, fb2px(x, y)));
        end else begin
          checks++;
          if (fb2px(x, y) != 32'hFF00FFFF)
            fail($sformatf("case49 ca1 in px(%0d,%0d)=%08x exp=ff00ffff",
                           x, y, fb2px(x, y)));
        end
      end

    // ================= case 50: colorWriteMask on a BGRA attachment ====
    // VkColorComponentFlags name logical channels (R=1,G=2,B=4,A=8), not
    // byte positions.  On B8G8R8A8 the R channel is byte 2 and B is byte
    // 0, so an R-only mask must update byte 2 alone and a B-only mask
    // byte 0 alone.  Every earlier masked case used R8G8B8A8 or an
    // R/B-symmetric mask, which cannot tell the two mappings apart.
    // clear (0.2,0.2,0.2,0.5) -> BGRA word 0x80333333 (51,51,51,128).
    cases++;
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    for (int k = 0; k < 2; k++) begin
      // k=0: flat red, mask R -> byte 2 = 255.  k=1: flat blue, mask B
      // -> byte 0 = 255.  All other bytes keep the clear.
      automatic logic [31:0] exp_in = (k == 0) ? 32'h80FF3333
                                               : 32'h803333FF;
      automatic logic [31:0] cr = (k == 0) ? 32'h3F800000 : 32'h00000000;
      automatic logic [31:0] cb = (k == 0) ? 32'h00000000 : 32'h3F800000;
      d = mk_clear();
      d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_UNORM);
      d.clear_color[0] = 32'h3E4CCCCD;   // 0.2 -> 51
      d.clear_color[1] = 32'h3E4CCCCD;
      d.clear_color[2] = 32'h3E4CCCCD;
      d.clear_color[3] = 32'h3F000000;   // 0.5 -> 128
      do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
      put_vert(0, 32'hBF600000, 32'hBF600000,
                  cr, 32'h00000000, cb, 32'h3F800000);
      put_vert(1, 32'h3F400000, 32'hBF200000,
                  cr, 32'h00000000, cb, 32'h3F800000);
      put_vert(2, 32'hBF200000, 32'h3F600000,
                  cr, 32'h00000000, cb, 32'h3F800000);
      d = mk_draw();
      d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_UNORM);
      d.blend[0].mask = (k == 0) ? 4'b0001 : 4'b0100;
      do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      if (w_dpl.code != APU_SH_DONE_OK)
        fail($sformatf("case50 k=%0d code=%0d", k, w_dpl.code));
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (ref_px(x, y) == 32'hFFFF_FFFF) begin
            if (got != 32'h80333333)
              fail($sformatf("case50 k=%0d out px(%0d,%0d)=%08x expclr",
                             k, x, y, got));
          end else if (got != exp_in)
            fail($sformatf("case50 k=%0d in px(%0d,%0d)=%08x exp=%08x",
                           k, x, y, got, exp_in));
        end
    end

    // ================= case 51: logicOp is not applied to sRGB ========
    // VkLogicOp applies to integer and normalized-integer attachments
    // only; an sRGB attachment takes the plain source colour.  With
    // logicOpEnable set, blending is disabled on every attachment too.
    // INVERT ignores the source, and the ZERO/ONE blend would keep the
    // destination, so either mistake leaves a result far from the
    // case-5 encoding of the source.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_SRGB);
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F000000, 32'h3E800000, 32'h3ECCCCCD, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_SRGB);
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd10;            // INVERT
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_ZERO,
                  dst_c: APU_RAST_BF_ONE,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ZERO,
                  dst_a: APU_RAST_BF_ONE,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case51 code=%0d", w_dpl.code));
    // BGRA byte order: {a, r_srgb, g_srgb, b_srgb} — same as case 5
    ex = {8'hFF,
          APU_SRGB_ENC[f_u12(32'h3F000000)],
          APU_SRGB_ENC[f_u12(32'h3E800000)],
          APU_SRGB_ENC[f_u12(32'h3ECCCCCD)]};
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'hFF000000)
            fail($sformatf("case51 out px(%0d,%0d)=%08x expclr", x, y, got));
        end else if (px_bad(got, ex, 1))
          fail($sformatf("case51 px(%0d,%0d)=%08x exp~%08x",
                         x, y, got, ex));
      end

    // ================= case 52: blend on a BGRA sRGB attachment =======
    // The stored destination is sRGB-encoded: blending decodes it to
    // linear (APU_SRGB_TO_LIN, u16 / 65535), blends in linear, and
    // encodes the result; alpha stays linear.  Distinct r/g/b on both
    // source and destination so a channel-order slip in the decode or
    // the encode cannot cancel.  clear (0.2,0.6,0.8,0.4); flat source
    // (1.0,0.0,0.25,0.5); colour SRC_ALPHA/ONE_MINUS_SRC_ALPHA, alpha
    // ONE/ZERO -> a = 0.5 -> 128.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_SRGB);
    d.clear_color[0] = 32'h3E4CCCCD;   // 0.2
    d.clear_color[1] = 32'h3F19999A;   // 0.6
    d.clear_color[2] = 32'h3F4CCCCD;   // 0.8
    d.clear_color[3] = 32'h3ECCCCCD;   // 0.4 -> 102
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h3E800000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h3E800000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h3E800000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_B8G8R8A8_SRGB);
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case52 code=%0d", w_dpl.code));
    begin
      // stored destination bytes (what the clear encoded), r/g/b
      automatic logic [7:0] dr8 = APU_SRGB_ENC[f_u12(32'h3E4CCCCD)];
      automatic logic [7:0] dg8 = APU_SRGB_ENC[f_u12(32'h3F19999A)];
      automatic logic [7:0] db8 = APU_SRGB_ENC[f_u12(32'h3F4CCCCD)];
      // linear blend: src*0.5 + dst_linear*0.5
      automatic real rl = 1.0  * 0.5 +
                          (real'(APU_SRGB_TO_LIN[dr8]) / 65535.0) * 0.5;
      automatic real gl = 0.0  * 0.5 +
                          (real'(APU_SRGB_TO_LIN[dg8]) / 65535.0) * 0.5;
      automatic real bl = 0.25 * 0.5 +
                          (real'(APU_SRGB_TO_LIN[db8]) / 65535.0) * 0.5;
      automatic logic [31:0] exo = {8'd102, dr8, dg8, db8};
      ex = {8'd128,
            APU_SRGB_ENC[$rtoi(rl * 4095.0 + 0.5)],
            APU_SRGB_ENC[$rtoi(gl * 4095.0 + 0.5)],
            APU_SRGB_ENC[$rtoi(bl * 4095.0 + 0.5)]};
      $display("RAST_INFO case52 clr=%08x exp=%08x", exo, ex);
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (ref_px(x, y) == 32'hFFFF_FFFF) begin
            if (got != exo)
              fail($sformatf("case52 out px(%0d,%0d)=%08x expclr=%08x",
                             x, y, got, exo));
          end else if (px_bad(got, ex, 1))
            fail($sformatf("case52 px(%0d,%0d)=%08x exp~%08x",
                           x, y, got, ex));
        end
    end

    // ================= case 53: R16_UNORM mid-scale colour ===========
    // Unsigned 32768 is 32768/65535 = 0.50001 -> byte 128.  Case 25
    // feeds 65535 only, where a wrong scale hides behind the [0,1]
    // output clamp.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(1, 32'h3F500000, 32'hBF600000, 0, 0, 0, 0);
    put_vert(2, 32'hBF600000, 32'h3F500000, 0, 0, 0, 0);
    apwr(VB + 0*24 + 8, 32'h00008000);
    apwr(VB + 1*24 + 8, 32'h00008000);
    apwr(VB + 2*24 + 8, 32'h00008000);
    d = mk_draw();
    d.attr[1].fmt = APU_RAST_VF_R16_UNORM;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case53 code=%0d", w_dpl.code));
    checks++;
    got = fbpx(4, 4);
    if (px_bad(got, 32'hFF000080, 1))
      fail($sformatf("case53 px(4,4)=%08x exp~ff000080", got));

    // ================= case 54: D16 depth, near drawn first ===========
    // Case-7 triangles on a D16_UNORM depth attachment, drawn near
    // (z 0.2, green) then far (z 0.3, red) with LESS.  The far fragment
    // must lose against the stored 0.2 read back from u16; the readback
    // has to be u16/65535 for that.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D16_UNORM), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case54 dclear code=%0d", w_dpl.code));
    // near tri: screen (6,6),(24,6),(6,24); colour (0,1,0,a=z=0.2)
    put_vert(0, 32'hBF200000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(1, 32'h3F000000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(2, 32'hBF200000, 32'h3F000000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E4CCCCD);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D16_UNORM), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1; // LESS
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case54 near code=%0d", w_dpl.code));
    // far tri: screen (2,2),(29,2),(2,29); colour (1,0,0,a=z=0.3)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E99999A);
    put_vert(1, 32'h3F500000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E99999A);
    put_vert(2, 32'hBF600000, 32'h3F500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E99999A);
    d.vertex_count = 3;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case54 far code=%0d", w_dpl.code));
    // (10,10) inside both -> near green kept, depth 0.2 (0x3333);
    // (20,5) far only -> red, depth 0.3 (0x4CCD); (28,28) neither.
    begin
      int sx[3] = '{10, 20, 28};
      int sy[3] = '{10, 5, 28};
      logic [31:0] sexp[3] = '{32'h3300FF00, 32'h4D0000FF,
                              32'hFF000000};
      logic [15:0] sdep[3] = '{16'h3333, 16'h4CCD, 16'hFFFF};
      for (int s = 0; s < 3; s++) begin
        checks += 2;
        got = fbpx(sx[s], sy[s]);
        if (px_bad(got, sexp[s], 2))
          fail($sformatf("case54 px(%0d,%0d)=%08x exp~%08x",
                         sx[s], sy[s], got, sexp[s]));
        begin
          automatic int dv = int'(dbpx16(sx[s], sy[s])) - int'(sdep[s]);
          if (dv < -2 || dv > 2)
            fail($sformatf("case54 dep(%0d,%0d)=%04x exp~%04x",
                           sx[s], sy[s], dbpx16(sx[s], sy[s]), sdep[s]));
        end
      end
    end

    // ================= case 55: D16 late-Z ============================
    // A: red at z 0.2 through early-Z on D16.  B: green, fs_late with
    // written FragDepth 0.3 — must fail LESS against the stored 0.2, so
    // A's colour and depth stay on every covered pixel.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D16_UNORM), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E4CCCCD);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E4CCCCD);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D16_UNORM), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case55 A code=%0d", w_dpl.code));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3E99999A);
    sh_f8 = 2; sh_f8z = 32'h3E99999A;   // FragDepth 0.3
    d.vertex_count = 3;
    d.fs_late = 1'b1; d.fs_fdepth = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_f8 = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case55 B code=%0d", w_dpl.code));
    // A's flat red (1,0,0,0.2) = 0x330000FF and depth 0x3333 stay
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++)
        if (ref_px(x, y) != 32'hFFFF_FFFF) begin
          checks += 2;
          got = fbpx(x, y);
          if (px_bad(got, 32'h330000FF, 1))
            fail($sformatf("case55 px(%0d,%0d)=%08x exp 330000FF",
                           x, y, got));
          begin
            automatic int dv = int'(dbpx16(x, y)) - int'(16'h3333);
            if (dv < -2 || dv > 2)
              fail($sformatf("case55 dep(%0d,%0d)=%04x exp~3333",
                             x, y, dbpx16(x, y)));
          end
        end

    // ================= case 56: R32_SFLOAT raw colour ================
    // Single-word float attachment: the stored pixel is res_q[0] raw —
    // no UNORM conversion, no clamp.  Flat 2.5 (0x40200000) on the
    // case-2 triangle; a UNORM path would emit ~0x000000FF bytes.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.clear_color[0] = 32'h00000000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case56 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h00000000)
            fail($sformatf("case56 out px(%0d,%0d)=%08x exp 0",
                           x, y, got));
        end else begin
          automatic int dv = int'(got) - int'(32'h40200000);
          if (dv < -4 || dv > 4)
            fail($sformatf("case56 px(%0d,%0d)=%08x exp~40200000",
                           x, y, got));
        end
      end

    // ================= case 57: R32_SFLOAT CLEAR ==================
    // Attachment CLEAR on the raw format stores clear_color[0] raw.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.clear_color[0] = 32'h40490FDB;   // ~pi, raw bits
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case57 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (got != 32'h40490FDB)
          fail($sformatf("case57 px(%0d,%0d)=%08x exp 40490FDB",
                         x, y, got));
      end

    // ============ case 58: R32_UINT raw colour ======================
    // Integer attachment: res_q[0] stored raw.  Point draws (no
    // interpolation — a single vertex's varying is exact) drive the
    // 32-bit word 0x00012345; as an f32 it is a subnormal a triangle's
    // fractional-lambda chain could round, so points are used (the
    // case-42 mechanism).  Four spread pixels.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.clear_color[0] = 32'h00000000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, f2s(4.5/16.0  - 1.0), f2s(4.5/16.0  - 1.0),
                32'h00012345, 32'h00012345, 32'h00012345, 32'h3F800000);
    put_vert(1, f2s(12.5/16.0 - 1.0), f2s(20.5/16.0 - 1.0),
                32'h00012345, 32'h00012345, 32'h00012345, 32'h3F800000);
    put_vert(2, f2s(20.5/16.0 - 1.0), f2s(12.5/16.0 - 1.0),
                32'h00012345, 32'h00012345, 32'h00012345, 32'h3F800000);
    put_vert(3, f2s(28.5/16.0 - 1.0), f2s(28.5/16.0 - 1.0),
                32'h00012345, 32'h00012345, 32'h00012345, 32'h3F800000);
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.topology = 8'd0;
    d.vertex_count = 4;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case58 code=%0d", w_dpl.code));
    begin
      automatic int npts = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (got == 32'h00012345) npts++;
          else if (got != 32'h00000000)
            fail($sformatf("case58 px(%0d,%0d)=%08x exp 0/12345",
                           x, y, got));
        end
      if (npts != 4)
        fail($sformatf("case58 covered=%0d exp 4", npts));
      checks += 4;
      if (fbpx(4, 4)  != 32'h00012345 || fbpx(12, 20) != 32'h00012345 ||
          fbpx(20, 12) != 32'h00012345 || fbpx(28, 28) != 32'h00012345)
        fail("case58 point pixels not 00012345");
    end

    // ============ case 59: R32_UINT colourWriteMask =================
    // Only the R bit matters: set -> all four bytes written, clear ->
    // pixel untouched.  Attachment pre-cleared to 0xDEADBEEF.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.clear_color[0] = 32'hDEADBEEF;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.topology = 8'd0;
    d.vertex_count = 4;
    d.blend[0].mask = 4'b1110;      // R clear -> nothing written
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case59 maskoff code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (got != 32'hDEADBEEF)
          fail($sformatf("case59 masked px(%0d,%0d)=%08x exp deadbeef",
                         x, y, got));
      end
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.topology = 8'd0;
    d.vertex_count = 4;
    d.blend[0].mask = 4'b0001;      // R set -> covered px written
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case59 maskon code=%0d", w_dpl.code));
    begin
      automatic int npts = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (got == 32'h00012345) npts++;
          else if (got != 32'hDEADBEEF)
            fail($sformatf("case59 px(%0d,%0d)=%08x exp deadbeef/12345",
                           x, y, got));
        end
      if (npts != 4)
        fail($sformatf("case59 covered=%0d exp 4", npts));
    end

    // ============ case 60: R32_UINT logic op ========================
    // VkLogicOp applies to R32_UINT on the whole 32-bit word:
    // source res_q[0] op destination word, bitwise.  XOR of
    // 0x00012345 with the 0x0F0F0F0F clear.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.clear_color[0] = 32'h0F0F0F0F;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.topology = 8'd0;
    d.vertex_count = 4;
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd6;              // XOR
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case60 code=%0d", w_dpl.code));
    begin
      automatic int npts = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          checks++;
          got = fbpx(x, y);
          if (got == 32'h0F0E2C4A) npts++;
          else if (got != 32'h0F0F0F0F)
            fail($sformatf("case60 px(%0d,%0d)=%08x exp 0f0f0f0f/0f0e2c4a",
                           x, y, got));
        end
      if (npts != 4)
        fail($sformatf("case60 covered=%0d exp 4", npts));
    end

    // ============ case 61: R32_SFLOAT + logicOp INVERT =============
    // Like sRGB, a float attachment takes the plain source colour —
    // the logic op is not applied.  INVERT of the zero clear would be
    // 0xFFFFFFFF; the covered pixels must hold ~0x40200000 instead.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.clear_color[0] = 32'h00000000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h40200000, 32'h40200000, 32'h40200000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.logic_op_en = 1'b1;
    d.logic_op = 4'd10;             // INVERT
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case61 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (got != 32'h00000000)
            fail($sformatf("case61 out px(%0d,%0d)=%08x exp 0",
                           x, y, got));
        end else begin
          automatic int dv = int'(got) - int'(32'h40200000);
          if (dv < -4 || dv > 4)
            fail($sformatf("case61 px(%0d,%0d)=%08x exp~40200000",
                           x, y, got));
        end
      end

    // ============ case 62: blend refused on raw32 ==================
    // Blending is not supported on either raw format: blendEnable is
    // refused at record legality (UNSUPPORTED, nothing drawn) exactly
    // like R8G8B8A8_UINT.  The attachment keeps its clear.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.clear_color[0] = 32'h40490FDB;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_SFLOAT);
    d.blend[0].en = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_UNSUPPORTED)
      fail($sformatf("case62 sf+blend code=%0d exp UNSUPPORTED",
                     w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (got != 32'h40490FDB)
          fail($sformatf("case62 sf px(%0d,%0d)=%08x exp 40490FDB",
                         x, y, got));
      end
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.clear_color[0] = 32'h0000ABCD;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R32_UINT);
    d.blend[0].en = 1'b1;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_UNSUPPORTED)
      fail($sformatf("case62 u+blend code=%0d exp UNSUPPORTED",
                     w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        got = fbpx(x, y);
        if (got != 32'h0000ABCD)
          fail($sformatf("case62 u px(%0d,%0d)=%08x exp 0000abcd",
                         x, y, got));
      end
    end

    // ============ case 70: R8_UNORM clear ==========================
    // 1 B/px sub-word attachment: four pixels share one 32-bit word,
    // row pitch align(32*1,64)=64.  Only the R channel stores.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    d.clear_color[0] = 32'h3E800000;   // 0.25 -> UNORM8 64
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case70 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (r8px(x, y) != 8'h40)
          fail($sformatf("case70 px(%0d,%0d)=%02x exp 40",
                         x, y, r8px(x, y)));
      end

    // ============ case 71: R8_UNORM draw ============================
    // covered px store the interpolated R channel as UNORM8; the
    // uncovered px keep the clear byte.  Same geometry/refs as case2.
    cases++;
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case71 code=%0d", w_dpl.code));
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        logic [7:0]  eb;
        checks++;
        if (rpx == 32'hFFFF_FFFF) eb = 8'h40;
        else eb = rpx[7:0];
        if (rpx == 32'hFFFF_FFFF) begin
          if (r8px(x, y) != eb)
            fail($sformatf("case71 out px(%0d,%0d)=%02x exp %02x",
                           x, y, r8px(x, y), eb));
        end else begin
          automatic int dv = int'(r8px(x, y)) - int'(eb);
          if (dv < -1 || dv > 1) begin
            mism++;
            if (mism <= 12)
              $display("case71 px(%0d,%0d)=%02x ref=%02x",
                       x, y, r8px(x, y), eb);
          end
        end
      end
    checks++;
    if (mism != 0) fail($sformatf("case71 mism=%0d", mism));

    // ============ case 72: R8G8_UNORM clear =========================
    // 2 B/px sub-word attachment: two pixels share one 32-bit word,
    // row pitch align(32*2,64)=64.  R and G channels store.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    d.clear_color[0] = 32'h3E800000;   // R 0.25 -> 64
    d.clear_color[1] = 32'h3F000000;   // G 0.5  -> 128
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case72 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (rg8px(x, y) != 16'h8040)
          fail($sformatf("case72 px(%0d,%0d)=%04x exp 8040",
                         x, y, rg8px(x, y)));
      end

    // ============ case 73: R8G8_UNORM draw ==========================
    // covered px store interpolated {G,R} as two UNORM8 lanes.
    cases++;
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case73 code=%0d", w_dpl.code));
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        logic [15:0] eb;
        checks++;
        if (rpx == 32'hFFFF_FFFF) eb = 16'h8040;
        else eb = {rpx[15:8], rpx[7:0]};   // {g,r}
        if (rpx == 32'hFFFF_FFFF) begin
          if (rg8px(x, y) != eb)
            fail($sformatf("case73 out px(%0d,%0d)=%04x exp %04x",
                           x, y, rg8px(x, y), eb));
        end else begin
          automatic logic [15:0] g16 = rg8px(x, y);
          automatic int drv = int'(g16[7:0]) - int'(eb[7:0]);
          automatic int dgv = int'(g16[15:8]) - int'(eb[15:8]);
          if (drv < -1 || drv > 1 || dgv < -1 || dgv > 1) begin
            mism++;
            if (mism <= 12)
              $display("case73 px(%0d,%0d)=%04x ref=%04x",
                       x, y, g16, eb);
          end
        end
      end
    checks++;
    if (mism != 0) fail($sformatf("case73 mism=%0d", mism));

    // ============ case 74: R8 write mask ============================
    // colourWriteMask bit0 (R) clear -> the pixel's only lane is
    // masked: the draw stores nothing and the clear survives.  The
    // G/B/A mask bits name channels R8 does not have and are ignored.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    d.clear_color[0] = 32'h3E800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    d.blend[0].mask = 4'hE;              // R masked off
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case74 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (r8px(x, y) != 8'h40)
          fail($sformatf("case74 px(%0d,%0d)=%02x exp 40",
                         x, y, r8px(x, y)));
      end

    // ============ case 75: RG8 partial write mask ===================
    // mask = R only (bit0 set, bit1 clear): covered px keep the clear
    // G lane and take the shaded R lane — the mask must select lanes
    // inside the 2-byte pixel, not bytes of a 4-byte word.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    d.clear_color[0] = 32'h3E800000;   // R clear 64
    d.clear_color[1] = 32'h3F000000;   // G clear 128
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    d.blend[0].mask = 4'hD;              // R on, G off (B/A bits ignored)
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case75 code=%0d", w_dpl.code));
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        logic [15:0] got16;
        checks++;
        got16 = rg8px(x, y);
        if (rpx == 32'hFFFF_FFFF) begin
          if (got16 != 16'h8040)
            fail($sformatf("case75 out px(%0d,%0d)=%04x exp 8040",
                           x, y, got16));
        end else begin
          automatic int drv = int'(got16[7:0]) - int'(rpx[7:0]);
          if (got16[15:8] != 8'h80 || drv < -1 || drv > 1) begin
            mism++;
            if (mism <= 12)
              $display("case75 px(%0d,%0d)=%04x ref_r=%02x",
                       x, y, got16, rpx[7:0]);
          end
        end
      end
    checks++;
    if (mism != 0) fail($sformatf("case75 mism=%0d", mism));

    // ============ case 76: R8/RG8 blend + XOR logic-op =============
    // Mandatory COLOR_ATTACHMENT_BLEND for the two sub-word UNORM
    // formats.  Flat src (alpha 0.25) over a known clear with
    // SRC_ALPHA/ONE_MINUS_SRC_ALPHA/ADD gives res = src*0.25 + dst*0.75
    // per present channel; R8 stores only R, RG8 stores R and G.  The
    // whole-32x32 per-pixel byte check also proves the sub-word write
    // strobes touch only each pixel's own beat lanes.
    cases++;
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    // ---- R8_UNORM blend: clear R=0.5->byte 128, src R=1.0 A=0.25 ----
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    d.clear_color[0] = 32'h3F000000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8_UNORM);
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case76 r8+blend code=%0d", w_dpl.code));
    // covered: 1.0*0.25 + (128/255)*0.75 = 0.6265 -> byte 160 (0xa0)
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (r8px(x, y) != 8'h80)
            fail($sformatf("case76 r8 out px(%0d,%0d)=%02x exp 80",
                           x, y, r8px(x, y)));
        end else if (r8px(x, y) != 8'hA0)
          fail($sformatf("case76 r8 px(%0d,%0d)=%02x exp a0",
                         x, y, r8px(x, y)));
      end
    // ---- R8G8_UNORM blend: clear {R=0.5->128,G=0.25->64}, src G=0.5 --
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    d.clear_color[0] = 32'h3F000000;
    d.clear_color[1] = 32'h3E800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h3F000000, 32'h00000000, 32'h3E800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3F800000, 32'h3F000000, 32'h00000000, 32'h3E800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3F800000, 32'h3F000000, 32'h00000000, 32'h3E800000);
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R8G8_UNORM);
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_SRC_ALPHA,
                  dst_c: APU_RAST_BF_OM_SRC_ALPHA,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ZERO,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case76 rg8+blend code=%0d", w_dpl.code));
    // covered: R->160, G=0.5*0.25+(64/255)*0.75=0.3132 -> 80 ({g,r}=50a0)
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (rg8px(x, y) != 16'h4080)
            fail($sformatf("case76 rg8 out px(%0d,%0d)=%04x exp 4080",
                           x, y, rg8px(x, y)));
        end else if (rg8px(x, y) != 16'h50A0)
          fail($sformatf("case76 rg8 px(%0d,%0d)=%04x exp 50a0",
                         x, y, rg8px(x, y)));
      end
    // Distinct bytes in both halves of a beat expose destination aliasing.
    for (int i = 0; i < 3; i++) begin
      apwr(VB + i*24 + 8, f2s(0.25));
      apwr(VB + i*24 + 12, f2s(0.75));
    end
    for (int bpp = 1; bpp <= 2; bpp++) begin
      for (int i = 0; i < 256; i++) begin
        apwr(FB + i*8, 32'h33221100);
        apwr(FB + i*8 + 4, 32'h77665544);
      end
      d = mk_draw();
      d.ca[0].fmt = bpp == 1 ? 8'(APU_IMG_FMT_R8_UNORM) : 8'(APU_IMG_FMT_R8G8_UNORM);
      d.logic_op_en = 1'b1; d.logic_op = 4'd6;
      do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      checks++;
      if (w_dpl.code != APU_SH_DONE_OK)
        fail($sformatf("case76 bpp=%0d code=%0d", bpp, w_dpl.code));
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          automatic logic [63:0] pattern = 64'h7766554433221100;
          automatic logic [15:0] expected = pattern >> (8*((x*bpp)%8));
          automatic logic [15:0] observed = bpp == 1 ? {8'h0, r8px(x,y)} : rg8px(x,y);
          if (ref_px(x,y) != 32'hFFFF_FFFF) expected ^= 16'hBF40;
          if (bpp == 1) expected[15:8] = 0;
          checks++;
          if (observed != expected)
            fail($sformatf("case76 bpp=%0d px(%0d,%0d)=%04x exp=%04x",
                           bpp, x, y, observed, expected));
        end
    end

    // ============ case 77: RGBA16F clear ===========================
    // 8 B/px wide attachment: one whole beat per pixel, four fp16
    // channels {A,B,G,R}.  The clear colours are exactly fp16-
    // representable so the packed word is exact: R=0.5->3800,
    // G=1.0->3C00, B=-2.0->C000, A=0.25->3400.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.clear_color[0] = 32'h3F000000;   // R 0.5  -> f16 3800
    d.clear_color[1] = 32'h3F800000;   // G 1.0  -> f16 3C00
    d.clear_color[2] = 32'hC0000000;   // B -2.0 -> f16 C000
    d.clear_color[3] = 32'h3E800000;   // A 0.25 -> f16 3400
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case77 code=%0d", w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (px16f(x, y) != 64'h3400_C000_3C00_3800)
          fail($sformatf("case77 px(%0d,%0d)=%016x exp 3400c0003c003800",
                         x, y, px16f(x, y)));
      end

    // ============ case 78: RGBA16F draw ============================
    // covered px store the four interpolated channels as fp16; the
    // uncovered px keep the f16 clear.  fp16 interpolation is checked
    // against the double-precision ref_pxf oracle within tolerance —
    // the bit-exact oracle is the device session, this is the unit
    // smoke for the 8 B write path + coverage.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.clear_color[0] = 32'h3F000000;   // R 0.5
    d.clear_color[1] = 32'h3F800000;   // G 1.0
    d.clear_color[2] = 32'h00000000;   // B 0.0
    d.clear_color[3] = 32'h3F800000;   // A 1.0
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case78 code=%0d", w_dpl.code));
    // clear f16: R=0.5->3800 G=1.0->3C00 B=0->0000 A=1->3C00
    begin
      automatic int ncov = 0;
      automatic real oc[4], dd;
      mism = 0;
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          automatic logic [63:0] px = px16f(x, y);
          checks++;
          if (ref_pxf(x, y, oc) == 0) begin
            // uncovered: must equal the f16 clear exactly
            if (px != 64'h3C00_0000_3C00_3800) begin
              mism++;
              if (mism <= 8)
                $display("case78 clr px(%0d,%0d)=%016x exp 3c0000003c003800",
                         x, y, px);
            end
          end else begin
            ncov++;
            // channels: px[15:0]=R [31:16]=G [47:32]=B [63:48]=A
            dd = f16r(px[15:0])  - oc[0];
            if (dd > 0.01 || dd < -0.01) begin mism++; end
            dd = f16r(px[31:16]) - oc[1];
            if (dd > 0.01 || dd < -0.01) begin mism++; end
            dd = f16r(px[47:32]) - oc[2];
            if (dd > 0.01 || dd < -0.01) begin mism++; end
            dd = f16r(px[63:48]) - oc[3];
            if (dd > 0.01 || dd < -0.01) begin
              mism++;
              if (mism <= 8)
                $display("case78 cov px(%0d,%0d)=%016x ref=(%g %g %g %g)",
                         x, y, px, oc[0], oc[1], oc[2], oc[3]);
            end
          end
        end
      checks++;
      if (ncov == 0) fail("case78 no covered px");
      if (mism != 0) fail($sformatf("case78 mism=%0d cov=%0d", mism, ncov));
    end

    // ============ case 79: RGBA16F blend ===========================
    // fp16 dst decode (S_ROP_DI cbpp==8) feeds the same fp32 blend
    // states, and rop_pix64 stores the result back to fp16.  Flat HDR
    // src (1.5,0.25,-1.0,0.5) over clear (0.5,1.0,0.0,1.0) with
    // ONE/ONE/ADD on colour and alpha gives src+dst per channel —
    // every result >1.0 stays exactly fp16-representable.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.clear_color[0] = 32'h3F000000;   // R 0.5 -> f16 3800
    d.clear_color[1] = 32'h3F800000;   // G 1.0 -> f16 3C00
    d.clear_color[2] = 32'h00000000;   // B 0.0 -> f16 0000
    d.clear_color[3] = 32'h3F800000;   // A 1.0 -> f16 3C00
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3FC00000, 32'h3E800000, 32'hBF800000, 32'h3F000000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h3FC00000, 32'h3E800000, 32'hBF800000, 32'h3F000000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h3FC00000, 32'h3E800000, 32'hBF800000, 32'h3F000000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.blend[0] = '{en: 1'b1,
                  src_c: APU_RAST_BF_ONE,
                  dst_c: APU_RAST_BF_ONE,
                  op_c:  APU_RAST_BO_ADD,
                  src_a: APU_RAST_BF_ONE,
                  dst_a: APU_RAST_BF_ONE,
                  op_a:  APU_RAST_BO_ADD,
                  mask:  4'hF,
                  pad:   '0};
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case79 rgba16f+blend code=%0d", w_dpl.code));
    // src+dst -> {A,B,G,R} fp16 = {1.5,-1.0,1.25,2.0} = 3e00bc003d004000
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (ref_px(x, y) == 32'hFFFF_FFFF) begin
          if (px16f(x, y) != 64'h3C00_0000_3C00_3800)
            fail($sformatf("case79 out px(%0d,%0d)=%016x exp clear",
                           x, y, px16f(x, y)));
        end else if (px16f(x, y) != 64'h3E00_BC00_3D00_4000)
          fail($sformatf("case79 px(%0d,%0d)=%016x exp 3e00bc003d004000",
                         x, y, px16f(x, y)));
      end

    // ============ case 80: RGBA16F logic-op refused ================
    // The logic op is 32-bit oriented and not implemented on the wide
    // format: refused UNSUPPORTED, attachment keeps its clear.
    cases++;
    d = mk_clear();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.clear_color[0] = 32'h3F000000;
    d.clear_color[1] = 32'h3F800000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    d = mk_draw();
    d.ca[0].fmt = 8'(APU_IMG_FMT_R16G16B16A16_SFLOAT);
    d.logic_op_en = 1'b1; d.logic_op = 4'd6;   // XOR
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_UNSUPPORTED)
      fail($sformatf("case80 rgba16f+lop code=%0d exp UNSUPPORTED",
                     w_dpl.code));
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        checks++;
        if (px16f(x, y) != 64'h3C00_0000_3C00_3800)
          fail($sformatf("case80 px(%0d,%0d)=%016x exp clear",
                         x, y, px16f(x, y)));
      end

    // ============ case 81: MRT eight attachments ================
    // ca_valid=8'hFF -> the ROP iterates at_q=0..7, the full widened
    // cursor range.  ca[0]=FB R8G8B8A8 gets the interpolated loc0
    // vertex colours (same triangle/ref as case47); ca[1..7]=FB2..FB8
    // B8G8R8A8 get the FS model's constant loc1..7 markers — eight
    // distinct colours so a wrong at_q->ca/FS-out-slot mapping, a
    // truncated cursor, or a [3:0]-capped array is caught.  Every
    // attachment 2..7 lives in its own 0x1000 region and is
    // sentinel-filled, so uncovered pixels prove per-attachment
    // coverage and a cross-attachment write is observable.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    ex = 32'hFF000000;                 // {a=255,b=0,g=0,r=0} R8G8B8A8
    // sentinel-fill attachments 1..7 (32x32x4 = 1024 words each)
    for (int i = 0; i < 1024; i++) begin
      apwr(FB2 + i*4, 32'h12345678);
      apwr(FB3 + i*4, 32'h12345678);
      apwr(FB4 + i*4, 32'h12345678);
      apwr(FB5 + i*4, 32'h12345678);
      apwr(FB6 + i*4, 32'h12345678);
      apwr(FB7 + i*4, 32'h12345678);
      apwr(FB8 + i*4, 32'h12345678);
    end
    // case-2 triangle + reference colours (identical coverage)
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    ref_col[0] = '{1.0, 0.0, 0.0, 1.0};
    ref_col[1] = '{0.0, 1.0, 0.0, 1.0};
    ref_col[2] = '{0.0, 0.0, 1.0, 1.0};
    d = mk_draw();
    d.ca_valid = 8'hFF;                        // ca[0] .. ca[7]
    // attachments 1..7: B8G8R8A8, one per FS-out location 1..7
    d.ca[1] = '{base: FB2, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[2] = '{base: FB3, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[3] = '{base: FB4, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[4] = '{base: FB5, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[5] = '{base: FB6, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[6] = '{base: FB7, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.ca[7] = '{base: FB8, size: 32'h1000, w: 16'd32, h: 16'd32,
               fmt: 8'(APU_IMG_FMT_B8G8R8A8_UNORM), mips: 5'd1,
               layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    // blend mask must cover all eight slots — mk_draw only presets 0..3.
    for (int i = 0; i < 8; i++) d.blend[i].mask = 4'hF;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case81 code=%0d", w_dpl.code));
    // ca[0]: interpolated loc0, same coverage + per-channel tolerance
    // as case47.  Outside the triangle FB keeps its clear.
    mism = 0;
    for (int y = 0; y < 32; y++)
      for (int x = 0; x < 32; x++) begin
        logic [31:0] rpx = ref_px(x, y);
        checks++;
        if (rpx == 32'hFFFF_FFFF) begin
          if (fbpx(x, y) != ex)
            fail($sformatf("case81 ca0 out px(%0d,%0d)=%08x expclr",
                           x, y, fbpx(x, y)));
        end else begin
          got = fbpx(x, y);
          for (int c = 0; c < 4; c++) begin
            automatic int dv = int'(got[8*c +: 8]) -
                               int'(rpx[8*c +: 8]);
            if (dv < -1 || dv > 1) begin
              mism++;
              if (mism <= 12)
                $display("case81 ca0 px(%0d,%0d)=%08x ref=%08x",
                         x, y, got, rpx);
            end
          end
          checks++;
        end
      end
    if (mism != 0)
      fail($sformatf("case81 %0d ca0 channel mismatches", mism));
    // ca[1..7]: constant loc markers, exact per-pixel.  Inside the
    // triangle each attachment holds its own marker word; outside it
    // keeps the 0x12345678 sentinel.
    for (int k = 1; k < 8; k++) begin
      automatic int unsigned bas;
      automatic logic [31:0] expw;
      case (k)
        1: begin bas = FB2; expw = 32'hFF00FFFF; end
        2: begin bas = FB3; expw = 32'hFFFF0000; end
        3: begin bas = FB4; expw = 32'hFF0000FF; end
        4: begin bas = FB5; expw = 32'hFFFFFF00; end
        5: begin bas = FB6; expw = 32'hFF00FF00; end
        6: begin bas = FB7; expw = 32'hFFFF00FF; end
        default: begin bas = FB8; expw = 32'hFF000000; end
      endcase
      for (int y = 0; y < 32; y++)
        for (int x = 0; x < 32; x++) begin
          logic [31:0] rpx = ref_px(x, y);
          checks++;
          if (rpx == 32'hFFFF_FFFF) begin
            if (fbatpx(bas, x, y) != 32'h12345678)
              fail($sformatf("case81 ca%0d out px(%0d,%0d)=%08x expsent",
                             k, x, y, fbatpx(bas, x, y)));
          end else begin
            if (fbatpx(bas, x, y) != expw)
              fail($sformatf("case81 ca%0d in px(%0d,%0d)=%08x exp=%08x",
                             k, x, y, fbatpx(bas, x, y), expw));
          end
        end
    end

    // A one-pixel scissor against x+y=32 leaves three helper lanes.
    // Clip w={1,2,1}; at pixel centres reciprocal W = 1-x/64. Read
    // the actual FS input stream, before UNORM conversion can hide errors.
    if (!perf_cohort) for (int rev = 0; rev < 2; rev++) begin
      automatic int before_fs = fs_batches;
      cases++;
      for (int i = 0; i < 3; i++) begin
        automatic int v = (rev && i != 0) ? 3-i : i;
        automatic real w = (v == 1) ? 2.0 : 1.0;
        apwr(VB + 32*i,    f2s(v == 1 ? w : -w));
        apwr(VB + 32*i+4,  f2s(v == 2 ? w : -w));
        apwr(VB + 32*i+8,  f2s(0.5*w));
        apwr(VB + 32*i+12, f2s(w));
        apwr(VB + 32*i+16, f2s(v == 1 ? 1.0 : 0.0));
        apwr(VB + 32*i+20, f2s(v == 2 ? 1.0 : 0.0));
        apwr(VB + 32*i+24, 0);
        apwr(VB + 32*i+28, f2s(1.0));
      end
      for (int l = 0; l < 4; l++)
        apwr(FB + (l/2)*FBP + (30+l%2)*4, 32'h12345678);
      sh_pos4 = 1'b1;
      d = mk_draw();
      d.cull = 0;
      d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
      d.attr[1].offset = 16;
      d.vb_stride[0] = 32;
      d.sc_x = 30; d.sc_y = 0; d.sc_w = 1; d.sc_h = 1;
      do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
      sh_pos4 = 1'b0;
      checks++;
      if (w_dpl.code != APU_SH_DONE_OK || fs_batches != before_fs + 1 ||
          sh_ctype_q != APU_SH_WORK_FS || sh_imm_q[0] != 4 || sh_imm_q[5][3:0] != 4'he)
        fail($sformatf("edge rev=%0d code=%0d count=%0d mask=%x", rev,
                       w_dpl.code, sh_imm_q[0], sh_imm_q[5]));
      for (int l = 0; l < 4; l++) begin
        automatic real x = 30.5 + (l%2);
        automatic real y = 0.5 + (l/2);
        automatic real invw = 1.0 - x/64.0;
        automatic int addr = int'(sh_imm_q[1]) + l*APU_SH_FSIN_STRIDE;
        for (int c = 0; c < 6; c++) begin
          automatic logic [31:0] value = i_mem.apm[apw_i(addr + c*4)];
          automatic logic [31:0] want;
          case (c)
            0: want = f2s(x);
            1: want = f2s(y);
            2: want = f2s(0.5);
            3: want = f2s(invw);
            4: want = f2s(x/64.0/invw);
            default: want = f2s(y/32.0/invw);
          endcase
          checks++;
          // f2s truncates the non-dyadic varying quotients.
          if (c < 4 ? value != want : (value < want-1 || value > want+2))
            fail($sformatf("edge rev=%0d lane=%0d word=%0d got=%08x exp=%08x",
                           rev, l, c, value, want));
        end
        checks++;
        if ((fbpx(30+l%2, l/2) == 32'h12345678) != (l != 0))
          fail($sformatf("edge rev=%0d lane=%0d wrong ROP coverage", rev, l));
      end
    end

    // Seventeen overlapping triangles, each with only lane 0 live. The
    // seventeenth must start the other record bank, not replace the first.
    begin
      automatic int before_fs = fs_batches;
      for (int p = 0; p < 17; p++)
        for (int v = 0; v < 3; v++)
          put_vert(3*p+v, f2s(v == 1 ? 1.0 : -1.0), f2s(v == 2 ? 1.0 : -1.0),
                   f2s((p+1)/32.0), 0, 0, f2s(0.5));
      for (int i = 0; i < 1024; i++) apwr(FB + 4*i, 32'h12345678);
      for (int k = 0; k <= 7; k++) begin
        cases++;
        d = mk_draw();
        d.fs_ordered = 1;
        d.msaa_samples = 1;
        d.sc_w = 1; d.sc_h = 1;
        d.vertex_count = 51;
        case (k)
          0: d.topology = 0;
          1: d.topology = 1;
          2: d.poly_mode = 1;
          3: d.msaa_samples = 4;
          4: d.sample_shading_en = 1;
          5: d.conserv_mode = 1;
          6: d.da_valid = 1;
          default: check_order = 1;
        endcase
        do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
        checks++;
        if (k < 7 && (w_dpl.code != APU_SH_DONE_UNSUPPORTED ||
                      fs_batches != before_fs || fbpx(0,0) != 32'h12345678))
          fail($sformatf("ordered layout %0d not refused cleanly", k));
      end
      check_order = 0;
      checks++;
      if (w_dpl.code != APU_SH_DONE_OK || fs_batches != before_fs + 2 ||
          ordered_records != 68 || fbpx(0,0) != 32'h80000087)
        fail($sformatf("ordered finish code=%0d records=%0d pixel=%x",
                       w_dpl.code, ordered_records, fbpx(0,0)));
      for (int i = 1; i < 1024; i++) begin
        checks++;
        if (fbpx(i%32, i/32) != 32'h12345678) fail("ordered helper wrote colour");
      end
    end

    // ================= fragmentShaderBarycentric ======================
    // FS-in record +144/+156 payload written by the rasterizer's BP
    // states; the FS stub checks every produced fragment against the
    // reference lambda (ref_lam) inside SH_RUN.
    // case A: unit clip w -> persp == nopersp == lambda.
    cases++;
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    ref_xi = '{512, 7168, 1536}; ref_yi = '{512, 1536, 7680};
    bv_w = '{1.0, 1.0, 1.0};
    sh_bary = 1; bary_seen = 1'b0;
    d = mk_draw();
    d.fs_bary_mask = 2'b11;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_bary = 0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("baryA code=%0d", w_dpl.code));

    // case B: clip w = {1,2,0.5} with pos.xy = ndc*w so the projected
    // triangle is identical (all quotients dyadic -> exact fp32) —
    // persp = (l_i/w_i)/sum(l_j/w_j) now differs measurably from
    // nopersp = l_i, proving both payload halves and the pv*rs path.
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // VB stride-32 pos4 layout {x,y,z,w}@0 {r,g,b,a}@16 (case-9 form)
    // v0 (-0.875,-0.875,z,1)  v1 (1.5,-1.25,0.5,2)  v2 (-0.3125,0.4375,0.25,0.5)
    apwr(VB +  0, 32'hBF600000); apwr(VB +  4, 32'hBF600000);
    apwr(VB +  8, 32'h3F000000); apwr(VB + 12, 32'h3F800000);
    apwr(VB + 16, 32'h3F800000); apwr(VB + 20, 32'h00000000);
    apwr(VB + 24, 32'h00000000); apwr(VB + 28, 32'h3F800000);
    apwr(VB + 32, 32'h3FC00000); apwr(VB + 36, 32'hBFA00000);
    apwr(VB + 40, 32'h3F000000); apwr(VB + 44, 32'h40000000);
    apwr(VB + 48, 32'h00000000); apwr(VB + 52, 32'h3F800000);
    apwr(VB + 56, 32'h00000000); apwr(VB + 60, 32'h3F800000);
    apwr(VB + 64, 32'hBEA00000); apwr(VB + 68, 32'h3EE00000);
    apwr(VB + 72, 32'h3E800000); apwr(VB + 76, 32'h3F000000);
    apwr(VB + 80, 32'h00000000); apwr(VB + 84, 32'h00000000);
    apwr(VB + 88, 32'h3F800000); apwr(VB + 92, 32'h3F800000);
    bv_w = '{1.0, 2.0, 0.5};
    sh_bary = 2; sh_pos4 = 1'b1; bary_seen = 1'b0;
    d = mk_draw();
    d.attr[0].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[0].offset = 12'd0;
    d.attr[1].fmt = APU_RAST_VF_RGBA32_SFLOAT;
    d.attr[1].offset = 12'd16;
    d.vb_stride[0] = 16'd32;
    d.fs_bary_mask = 2'b11;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    sh_bary = 0; sh_pos4 = 1'b0;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("baryB code=%0d", w_dpl.code));

    // ================= no-attachment draw (RP-L1) ======================
    // ca_valid=0 / da_valid=0 with ca[0] dims zeroed — the Vulkan 1.0
    // framebufferNoAttachmentsSampleCounts shape cmdexec emits for a
    // 0-attachment render pass.  whi_x/whi_y must fall back to the
    // unclamped bound (not ca[0].w-1 == -1, which would drop every
    // fragment), so covered samples still count for occlusion, and the
    // ROP retires each fragment in one cycle instead of stepping all
    // eight attachment slots.  The default 32x32 scissor/viewport and
    // the case-2 triangle give real coverage, so fragments must
    // rasterize and be counted.
    cases++;
    put_vert(0, 32'hBF600000, 32'hBF600000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF200000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF200000, 32'h3F600000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    d = mk_draw();
    d.ca_valid      = 8'h0;
    d.da_valid      = 1'b0;
    d.ca[0].w       = 16'd0;
    d.ca[0].h       = 16'd0;
    occ0 = int'(qstat[95:64]);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    checks++;
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("noatt code=%0d", w_dpl.code));
    // occlusion samples (q_occ_q, qstat[95:64]) must have advanced —
    // fragments rasterized and were counted, not dropped by whi==-1
    checks++;
    if (int'(qstat[95:64]) <= occ0)
      fail("noatt occlusion did not advance");

    // ================= case 95: FP10-B tile_buf HiZ early-reject ======
    // One draw (D32_SFLOAT + R8G8B8A8) carrying two overlapping
    // triangles over the same 16x16 tile: tri0 front z=0.25 red, tri1
    // back z=0.75 green.  tile_buf is cleared per draw, so the HiZ can
    // only cull tri1's fragments against tri0's depth *within* this
    // draw — exactly the intra-draw occlusion case FP10-B targets.
    // With TileBufEn=1 the fully-written 4x4 quads must reject tri1
    // before its DRAM depth read (perf_hiz_rej_q advances) while the
    // framebuffer and depth stay tri0's.
    cases++;
    // colour clear to opaque black
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // depth-only clear to 1.0
    d = '{op: APU_RAST_OP_NONE, default: '0};
    d.op = APU_RAST_OP_CLEAR;
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.clear_color[0] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case95 dclear code=%0d", w_dpl.code));
    // Both triangles share the same xy and must stay inside ONE 16x16
    // tile: u_tile_buf is a single-tile buffer that clears + re-anchors
    // on every tile crossing (tb_anchor_w -> tb_clear_w), so a draw
    // spanning several tiles would wipe tri0's depth before tri1
    // arrives.  Right triangle screen (3,3),(15,3),(3,15) -> hypotenuse
    // x+y<=18, legs x>=3/y>=3, all inside tile (0,0) (px<=15 -> [15:4]=0).
    // The 4x4 quad [4..7]^2 is strictly interior (farthest pixel corner
    // (8,8) sums 16 < 18; nearest leg margin 1) so tri0 writes all 16 of
    // its pixels -> hiz_full=1, hiz_max=0.25.  screen=(ndc+1)*16 in the
    // 32x32 viewport: screen 3 -> ndc -0.8125=0xBF500000, screen 15 ->
    // ndc -0.0625=0xBD800000.  Position.z = attr1.w = the per-vertex
    // alpha word, so z and the colour alpha coincide.
    //   tri0 verts 0..2: {r,g,b,a}={1,0,0,0.25} -> red,  z=0.25=0x3E800000
    //   tri1 verts 3..5: {r,g,b,a}={0,1,0,0.75} -> green,z=0.75=0x3F400000
    put_vert(0, 32'hBF500000, 32'hBF500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(1, 32'hBD800000, 32'hBF500000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(2, 32'hBF500000, 32'hBD800000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3E800000);
    put_vert(3, 32'hBF500000, 32'hBF500000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F400000);
    put_vert(4, 32'hBD800000, 32'hBF500000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F400000);
    put_vert(5, 32'hBF500000, 32'hBD800000,
                32'h00000000, 32'h3F800000, 32'h00000000, 32'h3F400000);
    d = mk_draw();
    d.da = '{base: DB, size: 32'h1000, w: 16'd32, h: 16'd32,
             fmt: 8'(APU_IMG_FMT_D32_SFLOAT), mips: 5'd1,
             layers: 10'd1, itype: 2'd1, samples: 2'd0, layer_bytes: 32'h1000};
    d.da_valid = 1'b1;
    d.depth_test = 1'b1; d.depth_write = 1'b1; d.depth_op = 3'd1; // LESS
    d.vertex_count = 6;   // TRIANGLE_LIST -> tri0 (0..2) then tri1 (3..5)
    hiz0 = int'(dut.gen_on.g_pipe[0].i_rast.gen_on.perf_hiz_rej_q);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case95 draw code=%0d", w_dpl.code));
    // the [4..7]^2 quad (= HiZ quad {qy=1,qx=1}) is covered only by tri0
    // (tri1 sits behind at z=0.75): every pixel stays tri0 red
    // {A~0x40,B=0,G=0,R=0xFF} and depth stays 0.25 (0x3E800000).  R=0xFF/
    // G=0/B=0 is what excludes tri1's green, so a missed depth reject
    // would still fail here.
    for (int yy = 4; yy <= 7; yy++)
      for (int xx = 4; xx <= 7; xx++) begin
        checks += 2;
        got = fbpx(xx, yy);
        if (px_bad(got, 32'h400000FF, 2))
          fail($sformatf("case95 px(%0d,%0d)=%08x exp~400000FF",
                         xx, yy, got));
        got = dbpx(xx, yy);
        begin
          automatic int dv = int'(got) - int'(32'h3E800000);
          if (dv < -2 || dv > 2)
            fail($sformatf("case95 dep(%0d,%0d)=%08x exp~3E800000",
                           xx, yy, got));
        end
      end
    // FP10-B: with TileBufEn=1 this draw must have HiZ-rejected at least
    // one of tri1's fragments in a fully-written 4x4 quad (the counter
    // is free-running, so compare against the pre-draw snapshot).
    if (TileBufEn) begin
      checks++;
      $display("RAST_INFO case95 hiz_rej=%0d",
               dut.gen_on.g_pipe[0].i_rast.gen_on.perf_hiz_rej_q - 32'(hiz0));
      if (dut.gen_on.g_pipe[0].i_rast.gen_on.perf_hiz_rej_q <= 32'(hiz0))
        fail("case95 HiZ early-reject did not fire");
    end

    // ================= case 96: W8 TES primitive generator ==============
    // A TES-enabled draw (quad domain, equal spacing, CCW) runs u_tess
    // through its full generate sequence and must retire DONE_OK; with
    // TessGsEn=1 the cumulative primitive counter must advance (a quad
    // patch at outer=4.0 -> a 4x4 grid = 32 triangles).
    cases++;
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    // opaque-red right triangle screen (4,4),(28,4),(4,28); hypotenuse
    // x+y<=32 covers pixel (8,8) well inside the 32x32 target
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.tes_en        = 1'b1;
    d.tess_domain   = 2'd1;        // quads
    d.tess_spacing  = 2'd0;        // equal
    d.tess_ccw      = 1'b1;
    // clear_color doubles as the TES outer/inner level slots (unused on
    // a DRAW record): all four = 4.0f -> outer=4.0, inner={4.0,4.0}
    d.clear_color[0] = 32'h40800000;
    d.clear_color[1] = 32'h40800000;
    d.clear_color[2] = 32'h40800000;
    d.clear_color[3] = 32'h40800000;
    tess0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_tess_prims_q);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case96 code=%0d", w_dpl.code));
    if (TessGsEn) begin
      checks++;
      $display("RAST_INFO case96 tess_prims=%0d",
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_tess_prims_q - 32'(tess0));
      if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_tess_prims_q <= 32'(tess0))
        fail("case96 TES primitive counter did not advance");
    end

    // ================= case 97: W8 GS primitive assembler ===============
    // 97a: TRI_STRIP, max_verts=6 (> the 3 emitted verts) -> 1 prim,
    //      3 verts accepted, no clamp; the triangle still rasterizes.
    // 97b: max_verts=0 -> zero-output invocation: DONE_OK without
    //      deadlock, counters do not advance, clamped=1, fb stays black.
    // 97c: 6-vertex draw, max_verts=3 -> verts clamp to 3 (1 TRI_STRIP
    //      prim), clamped=1.
    cases++;
    // ---- 97a ---------------------------------------------------------
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.gs_en        = 1'b1;
    d.gs_out_prim  = 2'd2;          // TRIANGLE_STRIP
    d.gs_max_verts = 9'd6;
    gsp0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q);
    gsv0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q);
    gsc0 = dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case97a code=%0d", w_dpl.code));
    if (TessGsEn) begin
      checks += 3;
      $display("RAST_INFO case97a gs_prims=%0d gs_verts=%0d clamped=%0d",
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q);
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0)) != 32'd1)
        fail("case97a GS prim counter != +1");
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0)) != 32'd3)
        fail("case97a GS vert counter != +3");
      if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q !== 1'b0)
        fail("case97a GS unexpectedly clamped");
    end
    // the original triangle still rasterizes (GS does not re-feed)
    checks++;
    if (px_bad(fbpx(8, 8), 32'hFF0000FF, 2))
      fail($sformatf("case97a px(8,8)=%08x exp~FF0000FF", fbpx(8, 8)));

    // ---- 97b ---------------------------------------------------------
    d = mk_clear();
    d.clear_color[0] = 32'h00000000;
    d.clear_color[1] = 32'h00000000;
    d.clear_color[2] = 32'h00000000;
    d.clear_color[3] = 32'h3F800000;
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_CLEAR_ATTACHMENTS_EXT));
    put_vert(0, 32'hBF400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(1, 32'h3F400000, 32'hBF400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    put_vert(2, 32'hBF400000, 32'h3F400000,
                32'h3F800000, 32'h00000000, 32'h00000000, 32'h3F800000);
    d = mk_draw();
    d.gs_en        = 1'b1;
    d.gs_out_prim  = 2'd2;
    d.gs_max_verts = 9'd0;          // zero-output GS invocation
    gsp0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q);
    gsv0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case97b code=%0d (zero-output GS deadlock?)",
                     w_dpl.code));
    if (TessGsEn) begin
      checks += 3;
      $display("RAST_INFO case97b gs_prims=%0d gs_verts=%0d clamped=%0d",
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q);
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0)) != 32'd0)
        fail("case97b GS prim counter advanced on zero-output");
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0)) != 32'd0)
        fail("case97b GS vert counter advanced on zero-output");
      if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q !== 1'b1)
        fail("case97b GS clamp flag not set");
      // zero-output GS draws nothing -> the covered pixel stays black.
      // (Only when TessGsEn=1: with the stage dormant the draw rasterizes
      // normally and (8,8) is the red triangle, verified in 97a.)
      checks++;
      if (px_bad(fbpx(8, 8), 32'hFF000000, 2))
        fail($sformatf("case97b px(8,8)=%08x exp~FF000000 (not black)",
                       fbpx(8, 8)));
    end

    // ---- 97c ---------------------------------------------------------
    // 6-vertex TRIANGLE_LIST (two triangles) but max_verts=3: only the
    // first 3 emits are accepted -> verts +3 (clamped), TRI_STRIP -> +1.
    put_vert(3, 32'h3F400000, 32'h3F400000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    put_vert(4, 32'hBE800000, 32'h3F400000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    put_vert(5, 32'h3F400000, 32'hBE800000,
                32'h00000000, 32'h00000000, 32'h3F800000, 32'h3F800000);
    d = mk_draw();
    d.gs_en        = 1'b1;
    d.gs_out_prim  = 2'd2;
    d.gs_max_verts = 9'd3;
    d.vertex_count = 6;              // two triangles, one draw/batch
    gsp0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q);
    gsv0 = int'(dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q);
    do_work(d, 32'(APU_VN_TYPE_VK_CMD_DRAW_EXT));
    if (w_dpl.code != APU_SH_DONE_OK)
      fail($sformatf("case97c code=%0d", w_dpl.code));
    if (TessGsEn) begin
      checks += 3;
      $display("RAST_INFO case97c gs_prims=%0d gs_verts=%0d clamped=%0d",
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0),
               dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q);
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_prims_q - 32'(gsp0)) != 32'd1)
        fail("case97c GS prim counter != +1");
      if ((dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_verts_q - 32'(gsv0)) != 32'd3)
        fail("case97c GS vert counter != +3 (clamped)");
      if (dut.gen_on.g_pipe[FEP].i_rast.gen_on.perf_gs_clamped_q !== 1'b1)
        fail("case97c GS clamp flag not set");
    end

    // ---- report ---------------------------------------------------------
    // draw-path counters: the suite draws and writes pixels, so both
    // must have moved, and no more pixels than busy cycles
    $display("STAT busy=%0d tris=%0d pixwr=%0d", rstat[31:0], rstat[63:32],
             rstat[95:64]);
    // FP0 stage-class split of the busy cycles, summed across every
    // raster pipe (cls_tot[k] aggregates g_pipe[p].gen_cls for all p).
    for (int p = 0; p < NE_TB; p++) begin
      show_writeback(p);
      $display("INTERP_PIPE id=%0d edges=%0d vary=%0d div_wait=%0d near_hits=%0d", p, edge_cycles[p], vary_cycles[p], div_wait[p], window_hits[p]);
    end
    $display("PERFR rast ctl=%0d clear=%0d gather=%0d vswait=%0d setup=%0d clip=%0d scan=%0d interp=%0d depth=%0d fswait=%0d merge=%0d mpw=%0d mpn=%0d fpw=%0d fpn=%0d",
             cls_tot[0], cls_tot[1], cls_tot[2], cls_tot[3], cls_tot[4],
             cls_tot[5], cls_tot[6], cls_tot[7], cls_tot[8], cls_tot[9],
             cls_tot[10], cls_tot[11], cls_tot[12], cls_tot[13], cls_tot[14]);
    checks++;
    if (cls_tot[0] + cls_tot[1] + cls_tot[2] + cls_tot[3] + cls_tot[4] +
        cls_tot[5] + cls_tot[6] + cls_tot[7] + cls_tot[8] + cls_tot[9] +
        cls_tot[10] != rstat[31:0]) begin
      fails++; $display("FAIL class partition");
    end
    checks++;
    if (rstat[63:32] == 0 || rstat[95:64] == 0 ||
        rstat[95:64] > rstat[31:0]) begin
      fails++; $display("FAIL draw-path counters");
    end
    // §3a query counters {fs_inv, occ, ia_prim, ia_vtx}: the suite
    // fetches vertices, assembles primitives and shades fragments, so
    // the fetch/assembly/fragment counters must all have moved, and
    // FS invocations (helpers included) can never drop below the
    // covered-sample occlusion count
    $display("QSTAT ia_vtx=%0d ia_prim=%0d occ=%0d fs_inv=%0d",
             qstat[31:0], qstat[63:32], qstat[95:64], qstat[127:96]);
    checks++;
    if (qstat[31:0] == 0 || qstat[63:32] == 0 || qstat[95:64] == 0 ||
        qstat[127:96] < qstat[95:64]) begin
      fails++; $display("FAIL query counters");
    end
    if (fails == 0)
      $display("PASS tb_g6lc_apu_rast cases=%0d checks=%0d cycles=%0d",
               cases, checks, cyc);
    else
      $display("FAIL tb_g6lc_apu_rast cases=%0d checks=%0d fails=%0d",
               cases, checks, fails);
    $display("RAST_INFO case2_cycles=%0d", c2_cyc);
    $finish;
  end

  // watchdog
  initial begin
    #2000000000;
    $display("FAIL watchdog timeout");
    $finish;
  end
endmodule
