// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Multi-Pipe Rasterizer Cluster (g6lc_apu_rast_cluster): scales raster
// throughput with RastPipes (1, 2, 4) while preserving exact drop-in
// interface compatibility with g6lc_apu_rast.
//
// Architecture & contract:
//   - RastPipes == 1: zero-overhead direct pass-through to one
//     g6lc_apu_rast (PipeCount=1, PipeId=0) — bit- and cycle-identical.
//   - RastPipes >  1 (2 or 4): RastPipes parallel g6lc_apu_rast engines,
//     each partitioning the framebuffer into disjoint 16-row screen
//     strips (PipeCount/PipeId inside g6lc_apu_rast).  Every CLEAR/DRAW
//     work record is broadcast in lockstep so all pipes rasterize the
//     same draw over their own strips.
//     * Work: accepted by all pipes on the same cycle (work_ready_o is
//       the AND of every pipe's ready).
//     * pg_req (vgpages ALLOC_PRIV): one outstanding cluster-wide,
//       granted round-robin, so each pipe carves a disjoint scratch
//       arena; the completion routes back to the grant owner.
//     * sh_work (VS/FS wave dispatch): fair round-robin with a lock held
//       from dispatch-accept until that wave's sh_done_i, routed strictly
//       to the owner.  Serialising launches keeps sh_done_i (which
//       carries only a VS/FS work_id, no pipe tag) unambiguous.
//     * mp_req (shared aperture memory port): fair round-robin grant with
//       an NR1 burst lock — ownership is held across every beat of a
//       multi-beat burst and until the closing last-flagged rsp_valid,
//       then the response stream routes back to the owner only.
//     * done/stat/qry_stat: done_o pulses once every pipe has completed
//       the work; query counters sum per-pipe fragment counters while
//       ia_vtx/ia_prim come from pipe 0 only (no PipeCount multiplication).
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 elaborates zero datapath cells, and the
// single-pipe path adds zero cells and zero cycles.

module g6lc_apu_rast_cluster
  import g6lc_apu_mp_pkg::*;
  import g6lc_apu_cmdexec_pkg::*;
  import g6lc_apu_sh_pkg::*;
  import g6lc_apu_rast_pkg::*;
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit               Enable           = 1'b0,
  parameter bit               PerfCountersEn  = 1'b0,
  parameter bit               PerfClassEn     = 1'b0,
  parameter int unsigned      VtxCacheEntries = 0,
  parameter bit               TileBufEn       = 1'b0,
  parameter bit               TessGsEn        = 1'b0,
  parameter int unsigned      ClearBurstBeats = 1,
  parameter int unsigned      ScanQuadsPerClk = 1,
  parameter int unsigned      InterpFmaLanes  = 2,
  parameter bit               RopFastEn       = 1'b0,
  parameter bit               InterpPipeEn    = 1'b0,
  parameter bit               RopWcEn         = 1'b0,
  parameter bit               VtxBurstEn      = 1'b0,
  // number of parallel raster pipes: 1 (pass-through), 2, 4 or 8.
  parameter int unsigned      RastPipes       = 1,
  // Wave-7C memory ports: 1 = all pipes share one arbitrated aperture
  // port (backward compatible — [0:0] connects to a scalar port); or
  // RastPipes = one aperture per pixel pipe (geometry shares port 0; no
  // other pixel contention). Other values use the shared single port.
  parameter int unsigned      MpPorts         = 1,
  // Wave-8: when RastPipes>1, allow each pipe to keep a VS/FS wave
  // in flight concurrently (tagged dispatch).  1'b0 restores the
  // Wave-7 single-owner sh_pend_q lock for A/B measurement.
  parameter bit               ShMultiInflight = 1'b1,
  // Wave-10B: opt-in post-setup triangle broadcast from Pipe 0 (default 0;
  // measured regression when Pipe 0 shares its FSM with pixel shading).
  parameter bit               PrimBcastEn     = 1'b0,
  // Wave-35 Cut-A1: decoupled geometry front-end.  When set (and PW>1) the
  // cluster instantiates ONE standalone GeomFeOnly producer (i_geom_fe)
  // that runs the gather/VS/TessGs front-end for EVERY draw and pushes
  // post-setup apu_fe_prim_t descriptors into a per-pipe FIFO (default depth four), while
  // all PW pipes become pure PixBeMode pixel consumers (they keep their
  // PipeId for tile ownership but never run a front-end).  This removes
  // the Wave-10B Pipe-0 producer/consumer FSM starvation AND the 8p8
  // duplicated clip/setup.  Default 0 -> 100% legacy, cycle-identical.
  parameter bit               GeomFeEn        = 1'b0,
  parameter int unsigned      PrimFifoDepth   = 0,
  parameter bit QuadPipeEn = 1'b0,
  parameter bit InterpAheadEn = 1'b0,
  parameter bit RopPipeEn = 1'b0,
  parameter bit DepthPipeEn = 1'b0,
  parameter bit TileFineEn = 1'b0,
  parameter bit RopBlendEn = 1'b0,
  parameter bit BatPipeEn = 1'b0,
  parameter bit TileRcacheEn = 1'b0,
  parameter bit               PrimEarlyEn     = 1'b0
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  input  logic              work_valid_i,
  output logic              work_ready_o,
  input  apu_cmdexec_work_t work_i,
  input  apu_rast_draw_t    rd_i,
  input  apu_sh_desc_t      desc_i,
  input  logic [6:0]        push_n_i,
  input  logic [2047:0]     push_i,
  output logic              done_o,
  output apu_sh_done_t      done_pl_o,
  output logic              sh_work_valid_o,
  input  logic              sh_work_ready_i,
  output logic [31:0]       sh_ctype_o,
  output logic [7:0][31:0]  sh_imm_o,
  output logic [2:0]        sh_slot_o,
  output apu_sh_desc_t      sh_desc_o,
  output logic [6:0]        sh_push_n_o,
  output logic [2047:0]     sh_push_o,
  input  logic              sh_done_i,
  input  apu_sh_done_t      sh_done_pl_i,
  input  logic              sh_drain_i,
  // Wave-8 tagged multi-inflight: sh_work_tag_o carries the granted
  // pipe index with each dispatch; sh_done_tag_i returns it so the done
  // routes back to the originating pipe.  Single-pipe ties tag to 0.
  // 4 bits: GeomFeEn grows the engine set to NE==PW+1 (up to 9 engines
  // for PW==8, indices 0..8); legacy PW<=8 stays in the low 3 bits.
  // sh_done_pipe slices the low CIDW bits on every consumer.
  output logic [3:0]        sh_work_tag_o,
  input  logic [3:0]        sh_done_tag_i,
  output logic [MpPorts-1:0]        mp_req_valid_o,
  input  logic [MpPorts-1:0]        mp_req_ready_i,
  output apu_mp_req_t [MpPorts-1:0] mp_req_o,
  input  logic [MpPorts-1:0]        mp_rsp_valid_i,
  input  apu_mp_rsp_t [MpPorts-1:0] mp_rsp_i,
  // CS-2c: dedicated per-pipe ROP write-combiner apertures — the same
  // {valid,ready,req,rsp_valid,rsp} shape as mp_req_*, carrying each
  // pipe's g6lc_apu_rop_wc NR1 write stream on its own apmem port when
  // MpPorts==RastPipes (production), or round-robin arbitrated onto
  // port 0 otherwise.  Every output is constant-0 while RopWcEn==0.
  output logic [MpPorts-1:0]        rop_mp_req_valid_o,
  input  logic [MpPorts-1:0]        rop_mp_req_ready_i,
  output apu_mp_req_t [MpPorts-1:0] rop_mp_req_o,
  input  logic [MpPorts-1:0]        rop_mp_rsp_valid_i,
  input  apu_mp_rsp_t [MpPorts-1:0] rop_mp_rsp_i,
  output logic              pg_req_valid_o,
  input  logic              pg_req_ready_i,
  output apu_vgpages_req_t  pg_req_o,
  input  logic              pg_cpl_valid_i,
  output logic              pg_cpl_ready_o,
  input  apu_vgpages_cpl_t  pg_cpl_i,
  output logic              busy_o,
  output logic [3*32-1:0]   stat_o,
  output logic [4*32-1:0]   qry_stat_o,
  output logic [31:0]       scratch_base_o,
  output logic              scratch_valid_o
);

  if (!Enable) begin : gen_off
    assign stat_o = '0;
    assign qry_stat_o = '0;
    assign work_ready_o = 1'b0;
    assign done_o = 1'b0; assign done_pl_o = '0;
    assign sh_work_valid_o = 1'b0; assign sh_ctype_o = '0;
    assign sh_imm_o = '0; assign sh_slot_o = '0;
    assign sh_desc_o = '{default: '0}; assign sh_push_n_o = '0; assign sh_push_o = '0;
    assign sh_work_tag_o = 4'd0;
    assign mp_req_valid_o = 1'b0; assign mp_req_o = '0;
    assign rop_mp_req_valid_o = '0; assign rop_mp_req_o = '0;
    assign pg_req_valid_o = 1'b0; assign pg_req_o = '0;
    assign pg_cpl_ready_o = 1'b0;
    assign busy_o = 1'b0;
    assign scratch_base_o = '0; assign scratch_valid_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | work_valid_i |
                    (|work_i) | (|rd_i) | (|desc_i) | (|push_n_i) |
                    (|push_i) | sh_work_ready_i | sh_done_i |
                    (|sh_done_pl_i) | (|sh_done_tag_i) | sh_drain_i |
                    mp_req_ready_i | mp_rsp_valid_i |
                    (|mp_rsp_i) | rop_mp_req_ready_i |
                    rop_mp_rsp_valid_i | (|rop_mp_rsp_i) |
                    pg_req_ready_i | pg_cpl_valid_i |
                    (|pg_cpl_i);
  end else begin : gen_on

    // Per-pipe handshake/result nets.  Pure broadcast inputs (work_i,
    // rd_i, desc_i, push_*, sh_drain_i, clk/rst/testmode) connect to every
    // pipe directly; only directional handshake and result signals are
    // per-pipe.  PW clamps RastPipes to >=1 so the generate loop and the
    // single-pipe path share one structure.
    localparam int unsigned PW   = (RastPipes <= 1) ? 1 : RastPipes;
    // Wave-35: NE = number of raster engines.  GeomFeEn (PW>1) adds ONE
    // standalone GeomFeOnly producer engine at index PW, so NE==PW+1; every
    // other configuration keeps NE==PW (100% identical engine count).
    localparam bit UseGeomFe = GeomFeEn && (PW > 1);
    localparam int unsigned NE   = UseGeomFe ? PW + 1 : PW;
    localparam int unsigned CIDW = $clog2(NE);

    logic [NE-1:0]            wv, wr, dn;
    logic [NE-1:0]            shv, shr, shsl, shpn, shdn;
    logic [NE-1:0]            mpv, mpr, mpsv, pgv, pgr, pgcv, pgcr;
    logic [NE-1:0]            ropv, ropr, roprspv;
    logic [NE-1:0]            bsy, scrv;
    apu_sh_done_t             dpl    [NE];
    logic [31:0]              shct   [NE];
    logic [7:0][31:0]         shim   [NE];
    apu_sh_desc_t             shde   [NE];
    logic [2047:0]            shps   [NE];
    apu_sh_done_t             shdpl  [NE];
    apu_mp_req_t              mpre   [NE];
    apu_mp_rsp_t              mpsp   [NE];
    apu_mp_req_t              ropreq [NE];
    apu_mp_rsp_t              roprsp [NE];
    apu_vgpages_req_t         pgre   [NE];
    apu_vgpages_cpl_t         pgcpl  [NE];
    logic [95:0]              stt    [NE];
    logic [127:0]             qst    [NE];
    logic [31:0]              scr    [NE];
    // Wave-7/35 front-end broadcast: only the producer engine's fe_*_o are
    // meaningful (consumers drive '0); every engine's fe_bat_done_o feeds
    // the barrier AND.
    logic [NE-1:0]             febv, fefl, fedc, febd, fenb;
    logic [31:0]              fevs   [NE];
    logic [63:0]              febk   [NE];
    logic [5:0]               fenv   [NE];
    // Per-engine broadcast / barrier inputs (identical to bs_* / fe_all_done
    // unless BatPipeEn decouples per-consumer batch headers in g_geomfe).
    logic [NE-1:0]            febvi, fefli, fedci, fetbi, feabd;
    logic [31:0]              fevsi  [NE];
    logic [63:0]              febki  [NE];
    logic [5:0]               fenvi  [NE];
    // AND of every engine's fe_bat_done_o — the legacy S_BATSYNC release.
    logic                     fe_all_done;
    // Wave-10B/35 shared post-setup triangle broadcast: the producer pushes
    // one apu_fe_prim_t per output triangle (fe_prim_mask_o selects the
    // consumer pipes owning its bbox) plus one eob token per vertex batch
    // into a per-consumer FIFO; consumers pop in S_PR_WAIT.
    // fe_tri_bcast_o is a held level consumers latch on fe_bat_valid_i.
    // Only the producer's fe_prim_* outputs are meaningful; every engine's
    // fe_bat_done_o still feeds the barrier AND.  Dead when PW<=1.
    logic [NE-1:0]            febcast;
    logic [NE-1:0]            fepv, fepr, fepp, fepa, fecr, feps;
    // Wave-35: fe_prim_mask_o is now pipe-indexed [7:0] — bit p targets
    // pixel pipe p (0..PipeCount-1).  Legacy PrimBcastEn producers leave
    // bit 0 clear (Pipe0 rasterizes its own share); a GeomFeOnly producer
    // targets every owning pixel pipe incl. pipe 0.
    logic [NE-1:0][7:0]       fepm;
    apu_fe_prim_t             fepo [NE], fepi [NE];

    // ---- Wave-35 GeomFeEn unified engine model -------------------------
    // NE = number of g6lc_apu_rast engines.  Legacy (!GeomFeEn): NE==PW,
    // engine 0 is the front-end/descriptor producer AND a rasterizer, and
    // engines 1..PW-1 are pixel consumers.  GeomFeEn (PW>1): NE==PW+1 —
    // engines 0..PW-1 are ALL pure PixBeMode pixel consumers (PipeId=p,
    // they keep tile ownership but never run a front-end) and engine PW is
    // the standalone GeomFeOnly producer (PipeId=0, front-end for EVERY
    // draw + descriptor push, never rasterizes).  fe_*_o/fe_*_i, the
    // request/done/busy/stat/qry/scratch arrays and every arbiter are
    // uniformly [NE]-indexed, so the SAME arbitration/aggregation logic
    // covers both modes; only the producer index PROD and the consumer
    // set differ.  bs_* are the broadcast-source wires every engine's
    // fe_*_i binds to (= the producer's fe_*_o; a producer ignores them).
    logic                     bs_bv, bs_fl, bs_dc, bs_tb;
    logic [31:0]              bs_vso;
    logic [63:0]              bs_brk;
    logic [5:0]               bs_nv;
    // broadcast producer engine index: legacy pipe 0, GeomFeEn engine PW.
    localparam int unsigned PROD = UseGeomFe ? PW : 0;
    assign bs_bv  = febv[PROD];  assign bs_vso = fevs[PROD];
    assign bs_brk = febk[PROD];  assign bs_nv  = fenv[PROD];
    assign bs_fl  = fefl[PROD];  assign bs_dc  = fedc[PROD];
    assign bs_tb  = febcast[PROD];

    for (genvar p = 0; p < NE; p++) begin : g_pipe
      g6lc_apu_rast #(
        .Enable(Enable), .PerfCountersEn(PerfCountersEn),
        .PerfClassEn(PerfClassEn),
        // Wave-7/35: front-end ownership.  Legacy: only engine 0 runs the
        // gather/VS/TessGs front-end -> peers get VtxCacheEntries=0 /
        // TessGsEn=0.  GeomFeEn: engine PW (i_geom_fe) is the ONLY front-end
        // -> it gets the real VtxCacheEntries/TessGsEn and every pixel pipe
        // (0..PW-1) gets 0.  PixBeMode makes each pixel pipe a broadcast
        // consumer regardless of PipeId (pipe 0 included); GeomFeOnly marks
        // engine PW as the never-rasterizing producer.
        .VtxCacheEntries(UseGeomFe ? ((p == PW) ? VtxCacheEntries : 0)
                                  : ((p == 0) ? VtxCacheEntries : 0)),
        // i_geom_fe never rasterizes -> no tile buffer, no ROP write-combiner,
        // no pixel interpolation pipe, no ROP fast path; InterpFmaLanes is
        // fixed at the legacy 2 (its varying producers don't interpolate).
        .TileBufEn(UseGeomFe && (p == PW) ? 1'b0 : TileBufEn),
        .TessGsEn(UseGeomFe ? ((p == PW) ? TessGsEn : 1'b0)
                          : ((p == 0) ? TessGsEn : 1'b0)),
        .ClearBurstBeats(ClearBurstBeats), .ScanQuadsPerClk(ScanQuadsPerClk),
        .InterpFmaLanes(UseGeomFe && (p == PW) ? 2 : InterpFmaLanes),
        .RopFastEn(UseGeomFe && (p == PW) ? 1'b0 : RopFastEn),
        .InterpPipeEn(UseGeomFe && (p == PW) ? 1'b0 : InterpPipeEn),
        .RopWcEn(UseGeomFe && (p == PW) ? 1'b0 : RopWcEn),
        .VtxBurstEn(VtxBurstEn),
        // i_geom_fe (engine PW) keeps PipeId=0 so fe_prod_w resolves and it
        // computes the peer mask over all PW pixel pipes; it never
        // rasterizes so its own tile ownership is moot.
        .PipeCount(PW), .PipeId((UseGeomFe && (p == PW)) ? 0 : p),
        .QuadPipeEn(QuadPipeEn),
        .InterpAheadEn(InterpAheadEn),
        .RopPipeEn(RopPipeEn),
        .DepthPipeEn(DepthPipeEn),
        .TileFineEn(TileFineEn),
        .RopBlendEn(RopBlendEn),
        .BatPipeEn(BatPipeEn),
        .TileRcacheEn(TileRcacheEn),
        .PrimBcastEn(PrimBcastEn),
        .PixBeMode(UseGeomFe && (p < PW)),
        .GeomFeOnly(UseGeomFe && (p == PW))
      ) i_rast (
        .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
        .work_valid_i(wv[p]), .work_ready_o(wr[p]),
        .work_i(work_i), .rd_i(rd_i), .desc_i(desc_i),
        .push_n_i(push_n_i), .push_i(push_i),
        .done_o(dn[p]), .done_pl_o(dpl[p]),
        .sh_work_valid_o(shv[p]), .sh_work_ready_i(shr[p]),
        .sh_ctype_o(shct[p]), .sh_imm_o(shim[p]), .sh_slot_o(shsl[p]),
        .sh_desc_o(shde[p]), .sh_push_n_o(shpn[p]), .sh_push_o(shps[p]),
        .sh_done_i(shdn[p]), .sh_done_pl_i(shdpl[p]), .sh_drain_i(sh_drain_i),
        .mp_req_valid_o(mpv[p]), .mp_req_ready_i(mpr[p]), .mp_req_o(mpre[p]),
        .mp_rsp_valid_i(mpsv[p]), .mp_rsp_i(mpsp[p]),
        .rop_mp_req_valid_o(ropv[p]), .rop_mp_req_ready_i(ropr[p]),
        .rop_mp_req_o(ropreq[p]),
        .rop_mp_rsp_valid_i(roprspv[p]), .rop_mp_rsp_i(roprsp[p]),
        .pg_req_valid_o(pgv[p]), .pg_req_ready_i(pgr[p]), .pg_req_o(pgre[p]),
        .pg_cpl_valid_i(pgcv[p]), .pg_cpl_ready_o(pgcr[p]), .pg_cpl_i(pgcpl[p]),
        .busy_o(bsy[p]), .stat_o(stt[p]), .qry_stat_o(qst[p]),
        .scratch_base_o(scr[p]), .scratch_valid_o(scrv[p]),
        // Wave-7/35: the producer's fe_*_o broadcast feeds every pipe's
        // fe_*_i through the bs_* source mux (pipe-0 outputs when !GeomFeEn,
        // i_geom_fe outputs when GeomFeEn); a producer instance ignores its
        // own inputs.  fe_all_done is the barrier AND, assigned per branch.
        .fe_bat_valid_o(febv[p]), .fe_vso_base_o(fevs[p]),
        .fe_brk_o(febk[p]), .fe_nv_o(fenv[p]),
        .fe_fault_o(fefl[p]), .fe_discard_o(fedc[p]),
        .fe_bat_done_o(febd[p]),
        .fe_bat_valid_i(febvi[p]), .fe_vso_base_i(fevsi[p]),
        .fe_brk_i(febki[p]), .fe_nv_i(fenvi[p]),
        .fe_fault_i(fefli[p]), .fe_discard_i(fedci[p]),
        .fe_all_bat_done_i(feabd[p]),
        .fe_tri_bcast_o(febcast[p]), .fe_tri_bcast_i(fetbi[p]),
        .fe_prim_vld_o(fepv[p]),   .fe_prim_rdy_i(fepr[p]),
        .fe_prim_o(fepo[p]),       .fe_prim_mask_o(fepm[p]),
        .fe_prim_pop_o(fepp[p]),   .fe_prim_avail_i(fepa[p]),
        .fe_prim_i(fepi[p]),
        .fe_clp_rd_o(fecr[p]),     .fe_peers_clp_safe_i(feps[p]),
        .fe_need_bat_o(fenb[p]));
    end


    // ------------------------------------------------------------------
    // RastPipes <= 1: structural pass-through — every cluster port is a
    // wire to pipe 0.  No arbitration, no aggregation cells.
    // ------------------------------------------------------------------
    if (PW <= 1) begin : g_single
      // Wave-7: single pipe -> front-end broadcast/barrier are dead;
      // release the (unreachable) S_BATSYNC unconditionally.
      assign fe_all_done = 1'b1;
      assign febvi[0] = bs_bv;  assign fevsi[0] = bs_vso;
      assign febki[0] = bs_brk; assign fenvi[0] = bs_nv;
      assign fefli[0] = bs_fl;  assign fedci[0] = bs_dc;
      assign fetbi[0] = bs_tb;  assign feabd[0] = fe_all_done;
      // bs_* broadcast source is assigned once at gen_on (PROD==0 -> pipe 0).
      assign fepr[0] = 1'b1;  assign fepa[0] = 1'b0; assign fepi[0] = '0;
      assign feps[0] = 1'b1;
      assign wv[0] = work_valid_i;
      assign work_ready_o = wr[0];
      assign done_o  = dn[0];
      assign done_pl_o = dpl[0];
      assign sh_work_valid_o = shv[0];
      assign sh_ctype_o = shct[0];
      assign sh_imm_o   = shim[0];
      assign sh_slot_o  = shsl[0];
      assign sh_desc_o  = shde[0];
      assign sh_push_n_o = shpn[0];
      assign sh_push_o  = shps[0];
      // single pipe: the only wave is always tag 0
      assign sh_work_tag_o = 4'd0;
      assign shr[0]   = sh_work_ready_i;
      assign shdn[0]  = sh_done_i && (sh_done_tag_i == 4'd0);
      assign shdpl[0] = shdn[0] ? sh_done_pl_i : '0;
      // Wave-7C: the lone pipe owns aperture port 0; ports 1..MpPorts-1
      // (only reachable if MpPorts>1 with a single pipe) stay idle.
      assign mp_req_valid_o[0] = mpv[0];
      assign mp_req_o[0]       = mpre[0];
      assign mpr[0]   = mp_req_ready_i[0];
      assign mpsv[0]  = mp_rsp_valid_i[0];
      assign mpsp[0]  = mp_rsp_i[0];
      for (genvar q = 1; q < MpPorts; q++) begin : g_mp_idle
        assign mp_req_valid_o[q] = 1'b0;
        assign mp_req_o[q]       = '0;
      end
      // CS-2c: the lone pipe's ROP write-combiner port rides rop port 0;
      // ports 1..MpPorts-1 (only reachable if MpPorts>1 with a single
      // pipe) stay idle, exactly like the mp map above.
      assign rop_mp_req_valid_o[0] = ropv[0];
      assign rop_mp_req_o[0]       = ropreq[0];
      assign ropr[0]     = rop_mp_req_ready_i[0];
      assign roprspv[0]  = rop_mp_rsp_valid_i[0];
      assign roprsp[0]   = rop_mp_rsp_i[0];
      for (genvar q = 1; q < MpPorts; q++) begin : g_rop_idle
        assign rop_mp_req_valid_o[q] = 1'b0;
        assign rop_mp_req_o[q]       = '0;
      end
      assign pg_req_valid_o = pgv[0];
      assign pg_req_o       = pgre[0];
      assign pgr[0]   = pg_req_ready_i;
      assign pgcv[0]  = pg_cpl_valid_i;
      assign pgcpl[0] = pg_cpl_i;
      assign pg_cpl_ready_o = pgcr[0];
      assign busy_o = bsy[0];
      assign stat_o = stt[0];
      assign qry_stat_o = qst[0];
      assign scratch_base_o = scr[0];
      assign scratch_valid_o = scrv[0];
    end

    // ------------------------------------------------------------------
    // RastPipes > 1 && !GeomFeEn: legacy broadcast — pipe 0 is the
    // front-end/descriptor producer, pipes 1..PW-1 are pixel consumers.
    // ------------------------------------------------------------------
    else if (!UseGeomFe) begin : g_multi
      // ---- work broadcast: all pipes accept the same record together --
      wire all_wr = &wr;
      assign work_ready_o = all_wr;
      for (genvar p = 0; p < PW; p++) begin : g_wv
        assign wv[p] = work_valid_i && all_wr;
      end
      // new work item accepted this cycle -> reset completion tracking
      wire work_acc = work_valid_i && work_ready_o;
      logic [PW-1:0]  seen_q;
      wire  [PW-1:0]  seen_nxt   = seen_q | dn;
      wire            all_done_w = (seen_nxt == {PW{1'b1}});

      // bs_* broadcast source is assigned once at gen_on (PROD==0 -> pipe 0).
      // Wave-7: the batch-end barrier releases once every still-running pipe
      // is parked at S_BATSYNC (already-retired/faulted peers satisfy seen_q).
      assign fe_all_done = &(febd | seen_q);
      for (genvar p = 0; p < PW; p++) begin : g_multi_fe
        assign febvi[p] = bs_bv;  assign fevsi[p] = bs_vso;
        assign febki[p] = bs_brk; assign fenvi[p] = bs_nv;
        assign fefli[p] = bs_fl;  assign fedci[p] = bs_dc;
        assign fetbi[p] = bs_tb;  assign feabd[p] = fe_all_done;
      end

      // ---- Wave-10B per-peer 2-deep descriptor FIFOs -------------------
      // Indexed by pipe number; pipe 0's slots stay unused (it is the
      // producer).  fq_n counts valid entries (0..2); fq_d0 is the head a
      // peer pops, fq_d1 the tail.  fepr[0] (Pipe0's push-ready) is the AND
      // over every mask-targeted peer of "not full" — a descriptor push is
      // accepted only when ALL its targets have a free slot, so Pipe0
      // stalls in S_PR_PUSH (never drops or reorders).
      logic [1:0]          fq_n  [PW];
      apu_fe_prim_t        fq_d0 [PW], fq_d1 [PW];
      logic [PW-1:0]       fq_full, fq_clip;
      // peers never push (fe_prim_rdy_i) or clip-gate (fe_peers_clp_safe_i)
      // — both inputs are dead on PipeId>0, tie them ready/safe.
      for (genvar q = 1; q < PW; q++) begin : g_peer_tie
        assign fepr[q] = 1'b1;
        assign feps[q] = 1'b1;
      end
      // push-blocked mask: bit p set when peer p is a push target AND full
      logic [PW-1:0] push_blk;
      always_comb begin
        push_blk = '0;
        for (int p = 1; p < PW; p++)
          push_blk[p] = fepm[0][p-1] & (fq_n[p] == 2'd2);
      end
      assign fepr[0] = ~|push_blk;
      // clp-ring safety for Pipe0's S_CLP_WAIT: unsafe while any peer has a
      // clip descriptor still queued in its FIFO (fq_clip) or actively
      // fetching varyings out of Pipe0's clp_q page (fecr = fe_clp_rd_o).
      for (genvar q = 1; q < PW; q++) begin : g_fq
        wire push_q = fepv[0] & fepr[0] & fepm[0][q-1];
        wire pop_q  = fepp[q];               // already gated by fepa[q]
        // head/tail valid + data
        assign fepa[q] = (fq_n[q] != 2'd0);
        assign fepi[q] = fq_d0[q];
        assign fq_full[q] = (fq_n[q] == 2'd2);
        assign fq_clip[q] = (fq_n[q] != 2'd0 && fq_d0[q].clip) ||
                            (fq_n[q] == 2'd2 && fq_d1[q].clip);
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            fq_n[q]  <= 2'd0;
            fq_d0[q] <= '0;
            fq_d1[q] <= '0;
          end else begin
            // Standard 2-deep FIFO.  pop_q needs fq_n!=0 (fe_prim_avail_i)
            // and push_q needs fq_n!=2 (fepr[0] blocks a full target), so a
            // same-cycle pop+push is reachable ONLY at fq_n==1: [A] -A +B
            // collapses to [B] with the pushed entry becoming the new head.
            // (The naive d0<=d1 shift would promote stale tail data here.)
            unique case ({pop_q, push_q})
              2'b00: ;                                  // hold
              2'b01: begin                              // push only, n<2
                if (fq_n[q] == 2'd0) fq_d0[q] <= fepo[0];
                else                 fq_d1[q] <= fepo[0];
                fq_n[q] <= fq_n[q] + 2'd1;
              end
              2'b10: begin                              // pop only, n>0
                if (fq_n[q] == 2'd2) fq_d0[q] <= fq_d1[q];
                // n==1 drains to empty; d0 becomes don't-care.
                fq_n[q] <= fq_n[q] - 2'd1;
              end
              2'b11: begin                              // pop+push == n==1
                fq_d0[q] <= fepo[0];                    // [A]-A+B -> [B]
                // fq_n stays 1.
              end
            endcase
          end
        end
      end
      // pipe0's own FIFO slots / push-side flags are unused; its pop-side
      // inputs (fe_prim_avail_i/fe_prim_i) are dead — PipeId==0 never pops.
      assign fq_full[0] = 1'b0; assign fq_clip[0] = 1'b0;
      assign fepa[0] = 1'b0;    assign fepi[0] = '0;
      assign feps[0] = ~|(fq_clip | fecr);

      // ---- aggregated outputs -----------------------------------------
      assign busy_o = |bsy;
      // stat_o {pixwr,tris,busy} and qry_stat_o {fs_inv,occ,ia_prim,
      // ia_vtx}: sum the per-pipe 32-bit fields.  ia_vtx/ia_prim are
      // counted on PipeId==0 inside the pipes, so their sums equal the
      // true draw totals (never multiplied by RastPipes).
      logic [31:0] stat_b, stat_t, stat_p;
      logic [31:0] qry_iv, qry_ip, qry_oc, qry_fi;
      always_comb begin
        stat_b = '0; stat_t = '0; stat_p = '0;
        qry_iv = '0; qry_ip = '0; qry_oc = '0; qry_fi = '0;
        for (int p = 0; p < PW; p++) begin
          stat_b += stt[p][31:0];
          stat_t += stt[p][63:32];
          stat_p += stt[p][95:64];
          qry_iv += qst[p][31:0];
          qry_ip += qst[p][63:32];
          qry_oc += qst[p][95:64];
          qry_fi += qst[p][127:96];
        end
      end
      assign stat_o = {stat_p, stat_t, stat_b};
      assign qry_stat_o = {qry_fi, qry_oc, qry_ip, qry_iv};
      // scratch: pipe 0's record carve base marks the on-chip window;
      // other pipes' carves fall through to the normal aperture path.
      assign scratch_base_o = scr[0];
      assign scratch_valid_o = scrv[0];

      // ================= done aggregation =============================
      // Each pipe pulses done_o once; done_o pulses the cycle the last
      // pipe reports (all_done_w), done_pl_o carries the first fault
      // payload seen across the whole set — including the completing
      // cycle's dones, which are merged combinationally because the
      // registered trackers reset on the same edge.
      logic           err_q, have_q;
      apu_sh_done_t   acc_q;
      logic [31:0]    wid_q, rob_q, rob_now;
      assign done_o = all_done_w;

      // this cycle's done contributions (combinational merge for the
      // completing cycle): first erroring payload, first work_id, summed
      // robustness.
      apu_sh_done_t   dn_err_pl;
      logic           dn_err_v, dn_wid_v;
      logic [31:0]    dn_wid;
      always_comb begin
        rob_now   = '0;
        dn_err_v  = 1'b0; dn_err_pl = '0;
        dn_wid_v  = 1'b0; dn_wid    = '0;
        for (int p = 0; p < PW; p++) begin
          if (dn[p]) begin
            rob_now += dpl[p].robust;
            if (!dn_wid_v) begin dn_wid = dpl[p].work_id; dn_wid_v = 1'b1; end
            if (!dn_err_v && (dpl[p].code != APU_SH_DONE_OK)) begin
              dn_err_pl = dpl[p]; dn_err_v = 1'b1;
            end
          end
        end
      end

      // effective payload: a prior registered error wins (first seen);
      // else this cycle's erroring done; else clean OK.
      wire            eff_err = err_q | dn_err_v;
      wire  [31:0]    eff_rob = rob_q + rob_now;
      wire  [31:0]    eff_wid = have_q ? wid_q : dn_wid;
      assign done_pl_o = eff_err
                        ? (err_q ? acc_q : dn_err_pl)
                        : '{code: APU_SH_DONE_OK, wave: '0, pc: '0,
                           robust: eff_rob, work_id: eff_wid};

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          seen_q  <= '0;
          err_q   <= 1'b0;
          have_q  <= 1'b0;
          acc_q   <= '0;
          wid_q   <= '0;
          rob_q   <= '0;
        end else if (work_acc || all_done_w) begin
          // fresh work item accepted, or the just-completed item reported
          // (its payload was already merged into done_pl_o this cycle).
          seen_q  <= '0;
          err_q   <= 1'b0;
          have_q  <= 1'b0;
          acc_q   <= '0;
          wid_q   <= '0;
          rob_q   <= '0;
        end else begin
          if (|dn) begin
            // non-completing dones accumulate into the registered
            // trackers for the eventual merged payload.
            if (!err_q)
              for (int p = 0; p < PW; p++)
                if (dn[p] && (dpl[p].code != APU_SH_DONE_OK)) begin
                  err_q <= 1'b1;
                  acc_q <= dpl[p];
                end
            if (!have_q)
              for (int p = 0; p < PW; p++)
                if (dn[p]) begin
                  wid_q  <= dpl[p].work_id;
                  have_q <= 1'b1;
                end
            rob_q <= rob_q + rob_now;
          end
          seen_q <= seen_nxt;
        end
      end

      // ================= sh_work arbitration ===========================
      // deferred round-robin mask LUT shared by both dispatch modes
      logic [PW-1:0] sh_hi_mask_lut [PW];
      always_comb begin
        for (int k = 0; k < PW; k++)
          sh_hi_mask_lut[k] = (k == PW - 1) ? {PW{1'b1}}
                                            : ({PW{1'b1}} << (k + 1));
      end

      if (ShMultiInflight) begin : g_sh_tag
        // ---- Wave-8: per-pipe tagged multi-inflight ------------------
        // Each pipe may keep one VS/FS wave in flight.  A registered
        // presentation slot (disp_pend_q/disp_owner_q) holds the granted
        // pipe's sideband stable until the shcluster accepts; the pipe is
        // then marked inflight until its tagged sh_done_i returns, which
        // frees it for the next wave the cycle AFTER (no same-cycle
        // double-grant).  sh_done_i routes strictly by sh_done_tag_i.
        logic [PW-1:0]   pipe_sh_inflight_q;
        logic            disp_pend_q;
        logic [CIDW-1:0] disp_owner_q;
        logic [PW-1:0]   sh_hi_mask_q;
        wire  [CIDW-1:0] sh_done_pipe = sh_done_tag_i[CIDW-1:0];

        // eligible = wants a dispatch, has no wave in flight, and is not
        // the pipe whose sideband is currently being presented
        wire [PW-1:0] disp_own_m = disp_pend_q
                                   ? (PW'(1) << disp_owner_q) : '0;
        wire [PW-1:0] sh_elig_v  = shv & ~pipe_sh_inflight_q & ~disp_own_m;
        wire [PW-1:0] sh_hi_v    = sh_elig_v & sh_hi_mask_q;
        wire          sh_any_hi  = |sh_hi_v;
        wire  [6:0]   sh_ctz_hi  = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_hi_v));
        wire  [6:0]   sh_ctz_lo  = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_elig_v));
        wire  [CIDW-1:0] sh_gnt  = sh_any_hi ? sh_ctz_hi[CIDW-1:0]
                                            : sh_ctz_lo[CIDW-1:0];
        wire  [CIDW-1:0] sh_sel  = disp_pend_q ? disp_owner_q : sh_gnt;

        assign sh_work_valid_o = disp_pend_q;
        assign sh_work_tag_o   = {{(4-CIDW){1'b0}}, sh_sel};
        assign sh_ctype_o = shct[sh_sel];
        assign sh_imm_o   = shim[sh_sel];
        assign sh_slot_o  = shsl[sh_sel];
        assign sh_desc_o  = shde[sh_sel];
        assign sh_push_n_o = shpn[sh_sel];
        assign sh_push_o  = shps[sh_sel];

        always_comb begin
          for (int p = 0; p < PW; p++) begin
            // the presented owner sees ready only while it is the grant
            // and the shcluster accepts this cycle
            shr[p]   = (disp_pend_q && (disp_owner_q == CIDW'(p)) &&
                        sh_work_ready_i) ? 1'b1 : 1'b0;
            // the done returns strictly to the pipe its tag names
            shdn[p]  = sh_done_i && (sh_done_pipe == CIDW'(p));
            shdpl[p] = shdn[p] ? sh_done_pl_i : '0;
          end
        end

        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            disp_pend_q        <= 1'b0;
            disp_owner_q       <= '0;
            pipe_sh_inflight_q <= '0;
            sh_hi_mask_q       <= '1;
          end else begin
            if (!disp_pend_q && |sh_elig_v) begin
              disp_pend_q  <= 1'b1;
              disp_owner_q <= sh_gnt;
            end else if (disp_pend_q && sh_work_ready_i) begin
              pipe_sh_inflight_q[disp_owner_q] <= 1'b1;
              disp_pend_q  <= 1'b0;
              sh_hi_mask_q <= sh_hi_mask_lut[disp_owner_q];
            end
            if (sh_done_i)
              pipe_sh_inflight_q[sh_done_pipe] <= 1'b0;
          end
        end
      end else begin : g_sh_lock
        // ---- Wave-7: single-owner lock (ShMultiInflight = 0 A/B) ------
        // Fair round-robin grant; once a wave is accepted the lock is
        // held (sh_pend_q/sh_owner_q) until its sh_done_i returns, and
        // that done is routed strictly to the owner.  sh_drain_i
        // broadcasts to all.  The tag output still names the owner so a
        // tagged shcluster routes the completion consistently.
        logic [PW-1:0] sh_hi_mask_q;
        wire  [PW-1:0] sh_req_v = shv;
        wire  [PW-1:0] sh_hi_v  = sh_req_v & sh_hi_mask_q;
        wire           sh_any_hi = |sh_hi_v;
        wire  [6:0]    sh_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_hi_v));
        wire  [6:0]    sh_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_req_v));
        wire  [CIDW-1:0] sh_gnt  = sh_any_hi ? sh_ctz_hi[CIDW-1:0]
                                            : sh_ctz_lo[CIDW-1:0];
        logic          sh_pend_q;
        logic [CIDW-1:0] sh_owner_q;
        wire  [CIDW-1:0] sh_sel   = sh_pend_q ? sh_owner_q : sh_gnt;
        wire  [CIDW-1:0] sh_done_pipe = sh_done_tag_i[CIDW-1:0];

        assign sh_work_valid_o = !sh_pend_q && |sh_req_v;
        assign sh_work_tag_o   = {{(4-CIDW){1'b0}}, sh_sel};
        assign sh_ctype_o = shct[sh_sel];
        assign sh_imm_o   = shim[sh_sel];
        assign sh_slot_o  = shsl[sh_sel];
        assign sh_desc_o  = shde[sh_sel];
        assign sh_push_n_o = shpn[sh_sel];
        assign sh_push_o  = shps[sh_sel];

        always_comb begin
          for (int p = 0; p < PW; p++) begin
            shr[p]   = (!sh_pend_q && |sh_req_v && (sh_gnt == CIDW'(p)))
                       ? sh_work_ready_i : 1'b0;
            shdn[p]  = (sh_pend_q && (sh_owner_q == CIDW'(p)) &&
                        (sh_done_pipe == CIDW'(p)))
                       ? sh_done_i : 1'b0;
            shdpl[p] = (sh_pend_q && (sh_owner_q == CIDW'(p)))
                       ? sh_done_pl_i : '0;
          end
        end

        wire sh_issue_w = !sh_pend_q && |sh_req_v && sh_work_ready_i;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            sh_pend_q  <= 1'b0;
            sh_owner_q <= '0;
          end else if (sh_issue_w) begin
            sh_pend_q  <= 1'b1;
            sh_owner_q <= sh_gnt;
          end else if (sh_pend_q && sh_done_i) begin
            sh_pend_q <= 1'b0;
          end
        end

        // deferred round-robin pointer: advance past the owner while held
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        sh_hi_mask_q <= '1;
          else if (sh_pend_q) sh_hi_mask_q <= sh_hi_mask_lut[sh_owner_q];
        end
      end

      // ================= mp_req aggregation ============================
      // Wave-7C: MpPorts==RastPipes gives every pipe a dedicated aperture
      // port — pipe p drives port p and each response routes straight back
      // (zero cluster arbitration, true per-pipe bandwidth).  Otherwise
      // all pipes share aperture port 0 through the fair round-robin NR1
      // burst-lock arbiter below; extra MpPorts>1 ports stay idle.
      if (MpPorts == PW) begin : g_mp_ded
        always_comb begin
          for (int p = 0; p < PW; p++) begin
            mpr[p]  = mp_req_ready_i[p];
            mpsv[p] = mp_rsp_valid_i[p];
            mpsp[p] = mp_rsp_i[p];
          end
        end
        for (genvar p = 0; p < PW; p++) begin : g_mpd
          assign mp_req_valid_o[p] = mpv[p];
          assign mp_req_o[p]       = mpre[p];
        end
      end else if (MpPorts > 1 && MpPorts < PW) begin : g_mp_grp
        // ---- grouped dedicated: MpPorts ports, GroupSz pipes each -----
        // GroupSz = PW/MpPorts (a power of two, e.g. RastPipes==8 on
        // MpPorts==4 -> 2 pipes/port).  Port j arbitrates pipes
        // j*GroupSz..j*GroupSz+GroupSz-1 with the identical fair
        // round-robin NR1 burst-lock as g_mp_sh, so a pair of pipes sharing
        // one aperture port never stalls while its sibling is idle, and
        // pipes in different groups never contend.  Every port keeps strict
        // per-pipe response ordering (ownership held to last rsp beat).
        localparam int unsigned GSZ = PW / MpPorts;
        localparam int unsigned LGW = $clog2(GSZ);
        // per-port arbitration results; pipe indices are GLOBAL (0..PW-1)
        logic [MpPorts-1:0]           mpg_pend;
        logic [MpPorts-1:0]           mpg_any;
        logic [MpPorts-1:0][CIDW-1:0] mpg_sel;    // = pend ? owner : gnt
        logic [MpPorts-1:0][CIDW-1:0] mpg_owner;  // burst owner (global)
        logic [MpPorts-1:0][LGW-1:0]  mpg_ownl;   // owner local idx (lut)
        // round-robin priority table shared by all groups (depends only
        // on GSZ): after owning pipe k, k+1..GSZ-1 then 0..k-1.
        logic [GSZ-1:0] mpg_hilut [GSZ];
        always_comb begin
          for (int k = 0; k < GSZ; k++)
            mpg_hilut[k] = (k == GSZ - 1) ? {GSZ{1'b1}}
                                           : ({GSZ{1'b1}} << (k + 1));
        end
        for (genvar j = 0; j < MpPorts; j++) begin : g_mpg
          localparam int unsigned GB = j * GSZ;
          // group-local request-valid slice: bit k = pipe GB+k
          wire [GSZ-1:0] mpv_g   = mpv[GB +: GSZ];
          logic [GSZ-1:0] mp_hi_mask_q;
          wire  [GSZ-1:0] mp_hi_v   = mpv_g & mp_hi_mask_q;
          wire           mp_any_hi = |mp_hi_v;
          wire  [6:0]    mp_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(mp_hi_v));
          wire  [6:0]    mp_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(mpv_g));
          wire  [LGW-1:0]  mp_gnt_l = mp_any_hi ? mp_ctz_hi[LGW-1:0]
                                              : mp_ctz_lo[LGW-1:0];
          // global pipe index of this cycle's grant (GB is GSZ-aligned so
          // the low LGW bits of the global index equal the local index)
          wire  [CIDW-1:0] mp_gnt_g = CIDW'(GB) + {{(CIDW-LGW){1'b0}}, mp_gnt_l};
          assign mpg_any[j]  = |mpv_g;
          assign mpg_sel[j]  = mpg_pend[j] ? mpg_owner[j] : mp_gnt_g;
          assign mp_req_valid_o[j] = mpg_pend[j] ? mpv[mpg_owner[j]]
                                  : (mpg_any[j] ? mpv[mpg_sel[j]] : 1'b0);
          assign mp_req_o[j]       = mpre[mpg_sel[j]];
          wire mpg_issue = !mpg_pend[j] && mpg_any[j] && mp_req_ready_i[j];
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) begin
              mpg_pend[j]  <= 1'b0;
              mpg_owner[j] <= '0;
              mpg_ownl[j]  <= '0;
              mp_hi_mask_q <= '1;
            end else begin
              if (mpg_issue) begin
                mpg_pend[j]  <= 1'b1;
                mpg_owner[j] <= mp_gnt_g;
                mpg_ownl[j]  <= mp_gnt_l;
              end else if (mpg_pend[j] && mp_rsp_valid_i[j] &&
                           mp_rsp_i[j].last) begin
                mpg_pend[j] <= 1'b0;
              end
              if (mpg_pend[j])
                mp_hi_mask_q <= mpg_hilut[mpg_ownl[j]];
            end
          end
        end
        // fan the per-port selections back to the owning pipes: pipe p is
        // served by port p/GSZ (GSZ is a power of two -> a shift).
        always_comb begin
          for (int p = 0; p < PW; p++) begin
            int unsigned pj = p / GSZ;
            mpr[p]    = (mp_req_ready_i[pj] && (mpg_sel[pj] == CIDW'(p)) &&
                         (mpg_pend[pj] || mpg_any[pj])) ? 1'b1 : 1'b0;
            mpsv[p]   = (mpg_pend[pj] && (mpg_owner[pj] == CIDW'(p)))
                        ? mp_rsp_valid_i[pj] : 1'b0;
            mpsp[p]   = (mpg_pend[pj] && (mpg_owner[pj] == CIDW'(p)))
                        ? mp_rsp_i[pj] : '0;
          end
        end
      end else begin : g_mp_sh
        // ---- shared: fair round-robin onto aperture port 0 ------------
        // Ownership is held from the first accepted beat until the
        // last-flagged response of that transaction, so a multi-beat
        // read burst or a write burst (beats streamed through req_ready,
        // single rsp after B) is never interleaved with another pipe.
        logic [PW-1:0] mp_hi_mask_q;
        wire  [PW-1:0] mp_hi_v  = mpv & mp_hi_mask_q;
        wire           mp_any_hi = |mp_hi_v;
        wire  [6:0]    mp_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(mp_hi_v));
        wire  [6:0]    mp_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(mpv));
        wire  [CIDW-1:0] mp_gnt  = mp_any_hi ? mp_ctz_hi[CIDW-1:0]
                                            : mp_ctz_lo[CIDW-1:0];
        logic            mp_pend_q;
        logic [CIDW-1:0] mp_owner_q;
        wire  [CIDW-1:0] mp_sel   = mp_pend_q ? mp_owner_q : mp_gnt;
        wire             mp_any   = |mpv;

        assign mp_req_valid_o[0] = mp_pend_q ? mpv[mp_owner_q]
                                          : (mp_any ? mpv[mp_gnt] : 1'b0);
        assign mp_req_o[0]       = mpre[mp_sel];

        always_comb begin
          for (int p = 0; p < PW; p++) begin
            mpr[p]  = (mp_req_ready_i[0] && (mp_sel == CIDW'(p)) &&
                       (mp_pend_q || mp_any)) ? 1'b1 : 1'b0;
            mpsv[p] = (mp_pend_q && (mp_owner_q == CIDW'(p)))
                      ? mp_rsp_valid_i[0] : 1'b0;
            mpsp[p] = (mp_pend_q && (mp_owner_q == CIDW'(p)))
                      ? mp_rsp_i[0] : '0;
          end
        end

        wire mp_issue_w = !mp_pend_q && mp_any && mp_req_ready_i[0];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            mp_pend_q  <= 1'b0;
            mp_owner_q <= '0;
          end else if (mp_issue_w) begin
            mp_pend_q  <= 1'b1;
            mp_owner_q <= mp_gnt;
          end else if (mp_pend_q && mp_rsp_valid_i[0] &&
                       mp_rsp_i[0].last) begin
            mp_pend_q <= 1'b0;
          end
        end

        logic [PW-1:0] mp_hi_mask_lut [PW];
        always_comb begin
          for (int k = 0; k < PW; k++)
            mp_hi_mask_lut[k] = (k == PW - 1) ? {PW{1'b1}}
                                              : ({PW{1'b1}} << (k + 1));
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        mp_hi_mask_q <= '1;
          else if (mp_pend_q) mp_hi_mask_q <= mp_hi_mask_lut[mp_owner_q];
        end

        // ports 1..MpPorts-1 (only when MpPorts is neither 1 nor PW)
        for (genvar q = 1; q < MpPorts; q++) begin : g_mps_idle
          assign mp_req_valid_o[q] = 1'b0;
          assign mp_req_o[q]       = '0;
        end
      end

      // ============ rop_mp_req aggregation (CS-2c) =====================
      // Mirrors the mp_req map exactly: MpPorts==PW gives every pipe a
      // dedicated ROP write aperture (production shape — vgtop always
      // passes MpPorts(RastPipes)); otherwise all pipes' combiner
      // streams share rop port 0 through the same fair round-robin NR1
      // burst-lock arbiter.  Every ropv[] is constant-0 while
      // RopWcEn==0, so this logic is dead in the legacy configuration.
      if (MpPorts == PW) begin : g_rop_ded
        always_comb begin
          for (int p = 0; p < PW; p++) begin
            ropr[p]    = rop_mp_req_ready_i[p];
            roprspv[p] = rop_mp_rsp_valid_i[p];
            roprsp[p]  = rop_mp_rsp_i[p];
          end
        end
        for (genvar p = 0; p < PW; p++) begin : g_ropd
          assign rop_mp_req_valid_o[p] = ropv[p];
          assign rop_mp_req_o[p]       = ropreq[p];
        end
      end else if (MpPorts > 1 && MpPorts < PW) begin : g_rop_grp
        // ---- grouped dedicated: MpPorts rop ports, GroupSz pipes each --
        // Identical structure to g_mp_grp: port j arbitrates pipes
        // j*GroupSz..j*GroupSz+GroupSz-1 with the same fair round-robin
        // NR1 burst-lock, so each pipe's ROP write-combiner stream keeps
        // strict ordering on its own aperture port.  Dead when RopWcEn==0
        // (every ropv[] is constant-0).
        localparam int unsigned GSZ = PW / MpPorts;
        localparam int unsigned LGW = $clog2(GSZ);
        logic [MpPorts-1:0]           rpg_pend;
        logic [MpPorts-1:0]           rpg_any;
        logic [MpPorts-1:0][CIDW-1:0] rpg_sel;
        logic [MpPorts-1:0][CIDW-1:0] rpg_owner;
        logic [MpPorts-1:0][LGW-1:0]  rpg_ownl;
        logic [GSZ-1:0] rpg_hilut [GSZ];
        always_comb begin
          for (int k = 0; k < GSZ; k++)
            rpg_hilut[k] = (k == GSZ - 1) ? {GSZ{1'b1}}
                                           : ({GSZ{1'b1}} << (k + 1));
        end
        for (genvar j = 0; j < MpPorts; j++) begin : g_ropg
          localparam int unsigned GB = j * GSZ;
          wire [GSZ-1:0] ropv_g  = ropv[GB +: GSZ];
          logic [GSZ-1:0] rop_hi_mask_q;
          wire  [GSZ-1:0] rop_hi_v   = ropv_g & rop_hi_mask_q;
          wire           rop_any_hi = |rop_hi_v;
          wire  [6:0]    rop_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(rop_hi_v));
          wire  [6:0]    rop_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(ropv_g));
          wire  [LGW-1:0]  rop_gnt_l = rop_any_hi ? rop_ctz_hi[LGW-1:0]
                                              : rop_ctz_lo[LGW-1:0];
          wire  [CIDW-1:0] rop_gnt_g = CIDW'(GB) + {{(CIDW-LGW){1'b0}}, rop_gnt_l};
          assign rpg_any[j]  = |ropv_g;
          assign rpg_sel[j]  = rpg_pend[j] ? rpg_owner[j] : rop_gnt_g;
          assign rop_mp_req_valid_o[j] = rpg_pend[j] ? ropv[rpg_owner[j]]
                                  : (rpg_any[j] ? ropv[rpg_sel[j]] : 1'b0);
          assign rop_mp_req_o[j]       = ropreq[rpg_sel[j]];
          wire rpg_issue = !rpg_pend[j] && rpg_any[j] && rop_mp_req_ready_i[j];
          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) begin
              rpg_pend[j]  <= 1'b0;
              rpg_owner[j] <= '0;
              rpg_ownl[j]  <= '0;
              rop_hi_mask_q <= '1;
            end else begin
              if (rpg_issue) begin
                rpg_pend[j]  <= 1'b1;
                rpg_owner[j] <= rop_gnt_g;
                rpg_ownl[j]  <= rop_gnt_l;
              end else if (rpg_pend[j] && rop_mp_rsp_valid_i[j] &&
                           rop_mp_rsp_i[j].last) begin
                rpg_pend[j] <= 1'b0;
              end
              if (rpg_pend[j])
                rop_hi_mask_q <= rpg_hilut[rpg_ownl[j]];
            end
          end
        end
        always_comb begin
          for (int p = 0; p < PW; p++) begin
            int unsigned pj = p / GSZ;
            ropr[p]    = (rop_mp_req_ready_i[pj] && (rpg_sel[pj] == CIDW'(p)) &&
                         (rpg_pend[pj] || rpg_any[pj])) ? 1'b1 : 1'b0;
            roprspv[p] = (rpg_pend[pj] && (rpg_owner[pj] == CIDW'(p)))
                         ? rop_mp_rsp_valid_i[pj] : 1'b0;
            roprsp[p]  = (rpg_pend[pj] && (rpg_owner[pj] == CIDW'(p)))
                         ? rop_mp_rsp_i[pj] : '0;
          end
        end
      end else begin : g_rop_sh
        // ---- shared: fair round-robin onto rop aperture port 0 --------
        // Identical burst-lock discipline to g_mp_sh: ownership is held
        // from the first accepted beat until the last-flagged response,
        // so a combiner's multi-beat NR1 write burst is never interleaved.
        logic [PW-1:0] rop_hi_mask_q;
        wire  [PW-1:0] rop_hi_v  = ropv & rop_hi_mask_q;
        wire           rop_any_hi = |rop_hi_v;
        wire  [6:0]    rop_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(rop_hi_v));
        wire  [6:0]    rop_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(ropv));
        wire  [CIDW-1:0] rop_gnt  = rop_any_hi ? rop_ctz_hi[CIDW-1:0]
                                            : rop_ctz_lo[CIDW-1:0];
        logic            rop_pend_q;
        logic [CIDW-1:0] rop_owner_q;
        wire  [CIDW-1:0] rop_sel   = rop_pend_q ? rop_owner_q : rop_gnt;
        wire             rop_any   = |ropv;

        assign rop_mp_req_valid_o[0] = rop_pend_q ? ropv[rop_owner_q]
                                          : (rop_any ? ropv[rop_gnt] : 1'b0);
        assign rop_mp_req_o[0]       = ropreq[rop_sel];

        always_comb begin
          for (int p = 0; p < PW; p++) begin
            ropr[p]    = (rop_mp_req_ready_i[0] && (rop_sel == CIDW'(p)) &&
                        (rop_pend_q || rop_any)) ? 1'b1 : 1'b0;
            roprspv[p] = (rop_pend_q && (rop_owner_q == CIDW'(p)))
                         ? rop_mp_rsp_valid_i[0] : 1'b0;
            roprsp[p]  = (rop_pend_q && (rop_owner_q == CIDW'(p)))
                         ? rop_mp_rsp_i[0] : '0;
          end
        end

        wire rop_issue_w = !rop_pend_q && rop_any && rop_mp_req_ready_i[0];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            rop_pend_q  <= 1'b0;
            rop_owner_q <= '0;
          end else if (rop_issue_w) begin
            rop_pend_q  <= 1'b1;
            rop_owner_q <= rop_gnt;
          end else if (rop_pend_q && rop_mp_rsp_valid_i[0] &&
                       rop_mp_rsp_i[0].last) begin
            rop_pend_q <= 1'b0;
          end
        end

        logic [PW-1:0] rop_hi_mask_lut [PW];
        always_comb begin
          for (int k = 0; k < PW; k++)
            rop_hi_mask_lut[k] = (k == PW - 1) ? {PW{1'b1}}
                                              : ({PW{1'b1}} << (k + 1));
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        rop_hi_mask_q <= '1;
          else if (rop_pend_q) rop_hi_mask_q <= rop_hi_mask_lut[rop_owner_q];
        end

        // ports 1..MpPorts-1 (only when MpPorts is neither 1 nor PW)
        for (genvar q = 1; q < MpPorts; q++) begin : g_rops_idle
          assign rop_mp_req_valid_o[q] = 1'b0;
          assign rop_mp_req_o[q]       = '0;
        end
      end

      // ================= pg_req arbitration ============================
      // One outstanding ALLOC_PRIV cluster-wide.  The requests are
      // one-shot at first work, so a lowest-set priority pointer keeps
      // each pipe's carve disjoint without needing a round-robin state;
      // hold until the completion is consumed by the owner.
      logic            pg_pend_q;
      logic [CIDW-1:0] pg_owner_q;
      wire  [6:0]     pg_ctz = g6lc_apu_bitops_pkg::f_ctz64(64'(pgv));
      wire  [CIDW-1:0] pg_gnt = pg_ctz[CIDW-1:0];
      wire             pg_any = |pgv;
      assign pg_req_valid_o = pg_pend_q ? pgv[pg_owner_q]
                                       : (pg_any ? pgv[pg_gnt] : 1'b0);
      assign pg_req_o       = pgre[pg_pend_q ? pg_owner_q : pg_gnt];
      assign pg_cpl_ready_o = pg_pend_q ? pgcr[pg_owner_q] : 1'b0;

      always_comb begin
        for (int p = 0; p < PW; p++) begin
          pgr[p]  = (pg_req_ready_i && !pg_pend_q && pg_any &&
                     (pg_gnt == CIDW'(p))) ? 1'b1 : 1'b0;
          pgcv[p] = (pg_pend_q && (pg_owner_q == CIDW'(p)))
                    ? pg_cpl_valid_i : 1'b0;
          pgcpl[p] = (pg_pend_q && (pg_owner_q == CIDW'(p)))
                     ? pg_cpl_i : '0;
        end
      end

      wire pg_issue_w = !pg_pend_q && pg_any && pg_req_ready_i;
      wire pg_done_w  = pg_pend_q && pg_cpl_valid_i && pg_cpl_ready_o;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          pg_pend_q  <= 1'b0;
          pg_owner_q <= '0;
        end else if (pg_issue_w) begin
          pg_pend_q  <= 1'b1;
          pg_owner_q <= pg_gnt;
        end else if (pg_done_w) begin
          pg_pend_q <= 1'b0;
        end
      end
    end

    // ==================================================================
    // RastPipes > 1 && GeomFeEn: decoupled geometry front-end (Cut A1).
    // NE==PW+1 engines: 0..PW-1 are PixBeMode pixel consumers (PipeId=p),
    // engine PW is the GeomFeOnly producer (PipeId=0, front-end for EVERY
    // draw + descriptor push, never rasterizes).  A parameterized per-consumer
    // apu_fe_prim_t FIFO lets the producer run up to Depth triangles ahead of
    // the slowest pixel pipe; fe_all_done ANDs every engine's S_BATSYNC.
    // ==================================================================
    else begin : g_geomfe
      // ---- work broadcast: all NE engines accept the same record -------
      wire all_wr = &wr;
      assign work_ready_o = all_wr;
      for (genvar p = 0; p < NE; p++) begin : g_wv
        assign wv[p] = work_valid_i && all_wr;
      end
      // new work item accepted this cycle -> reset completion tracking
      wire work_acc = work_valid_i && work_ready_o;
      logic [NE-1:0]  seen_q;
      wire  [NE-1:0]  seen_nxt   = seen_q | dn;
      wire            all_done_w = (seen_nxt == {NE{1'b1}});

      // barrier AND over every still-running engine's fe_bat_done_o
      // (already-retired/faulted engines satisfy seen_q so a consumer FS
      // fault never deadlocks i_geom_fe or remaining peers at S_BATSYNC).
      assign fe_all_done = &(febd | seen_q);
      if (!BatPipeEn) begin : g_bat_sync
        for (genvar p = 0; p < NE; p++) begin : g_sync_fe
          assign febvi[p] = bs_bv;  assign fevsi[p] = bs_vso;
          assign febki[p] = bs_brk; assign fenvi[p] = bs_nv;
          assign fefli[p] = bs_fl;  assign fedci[p] = bs_dc;
          assign fetbi[p] = bs_tb;  assign feabd[p] = fe_all_done;
        end
      end else begin : g_bat_pipe
        // Cut-3 BatPipeEn: 2-deep per-consumer batch-header FIFO + 2-bank
        // VSO credit tracking.  Pixel consumers exit S_BATSYNC immediately
        // (feabd[p]=1) without stalling on slower siblings; i_geom_fe runs
        // up to 1 vertex batch ahead into its alternate VSO bank, waiting
        // at S_BATSYNC only if any consumer still holds 2 unretired batches
        // (or until full drain on non-broadcast topologies).
        typedef struct packed {
          logic [31:0] vso;
          logic [63:0] brk;
          logic [5:0]  nv;
          logic        fl;
          logic        dc;
          logic        tb;
        } bfq_entry_t;

        logic            last_tb_q;
        logic [PW-1:0]   bat_pipe_ok;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)                    last_tb_q <= 1'b0;
          else if (work_acc || all_done_w) last_tb_q <= 1'b0;
          else if (bs_bv)                 last_tb_q <= bs_tb;
        end

        // Producer (PW) ignores its own fe_*_i broadcast inputs; its
        // S_BATSYNC releases as soon as the next VSO bank is free across
        // all PW consumers.
        assign febvi[PW] = 1'b0;  assign fevsi[PW] = '0;
        assign febki[PW] = '0;    assign fenvi[PW] = '0;
        assign fefli[PW] = 1'b0;  assign fedci[PW] = 1'b0;
        assign fetbi[PW] = 1'b0;
        assign feabd[PW] = &bat_pipe_ok;

        for (genvar p = 0; p < PW; p++) begin : g_bfq
          bfq_entry_t      bfq_d [2];
          logic            bfq_h;
          logic [1:0]      bfq_n;
          logic [1:0]      bat_inflight;
          wire bfq_push = bs_bv && !seen_q[p];
          wire bfq_pop  = (bfq_n != 2'd0) && fenb[p];
          wire bat_ret  = febd[p]; // feabd[p]==1 -> 1-cycle S_BATSYNC exit
          wire bfq_tail = bfq_h ^ bfq_n[0];
          wire bfq_entry_t bfq_head = bfq_d[bfq_h];

          assign febvi[p] = bfq_pop;
          assign fevsi[p] = bfq_head.vso;
          assign febki[p] = bfq_head.brk;
          assign fenvi[p] = bfq_head.nv;
          assign fefli[p] = bfq_head.fl;
          assign fedci[p] = bfq_head.dc;
          assign fetbi[p] = bfq_head.tb;
          assign feabd[p] = 1'b1;
          assign bat_pipe_ok[p] = seen_q[p] ||
                                  (last_tb_q
                                   ? ((bat_inflight < 2'd2) && (bfq_n < 2'd2))
                                   : (bat_inflight == 2'd0));

          always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) begin
              bfq_h        <= 1'b0;
              bfq_n        <= 2'd0;
              bat_inflight <= 2'd0;
              bfq_d[0]     <= '0;
              bfq_d[1]     <= '0;
            end else if (work_acc || all_done_w || dn[p]) begin
              bfq_h        <= 1'b0;
              bfq_n        <= 2'd0;
              bat_inflight <= 2'd0;
            end else begin
              if (bfq_push)
                bfq_d[bfq_tail] <= '{vso: bs_vso, brk: bs_brk, nv: bs_nv,
                                     fl: bs_fl, dc: bs_dc, tb: bs_tb};
              if (bfq_pop)
                bfq_h <= ~bfq_h;
              unique case ({bfq_push, bfq_pop})
                2'b10:   bfq_n <= bfq_n + 2'd1;
                2'b01:   bfq_n <= bfq_n - 2'd1;
                default: ;
              endcase
              unique case ({bfq_push, bat_ret})
                2'b10:   bat_inflight <= bat_inflight + 2'd1;
                2'b01:   bat_inflight <= bat_inflight - 2'd1;
                default: ;
              endcase
            end
          end
          // pragma translate_off
          assert property (@(posedge clk_i) disable iff (!rst_ni)
            bfq_push && !work_acc |-> (bfq_n < 2'd2 || bfq_pop));
          assert property (@(posedge clk_i) disable iff (!rst_ni)
            bat_inflight <= 2'd2);
          // pragma translate_on
        end
      end

      // S_PR_PUSH holds one immutable descriptor through the last ack.
      // A faster peer can consume it early but never receives it twice.
      localparam int unsigned Depth = PrimFifoDepth == 0 ? 4 : PrimFifoDepth;
      localparam int unsigned PtrW = $clog2(Depth);
      logic [PtrW:0] fq_n[PW];
      logic [PtrW-1:0] fq_h[PW];
      apu_fe_prim_t fq_d[PW][Depth-1:0];
      logic [PW-1:0] fq_clip, credit, ack_q;
      wire [PW-1:0] targets = fepm[PW][PW-1:0];
      wire [PW-1:0] pending = targets & ~ack_q;
      assign fepr[PW] = !(|(pending & ~credit));
      if (PrimEarlyEn) begin : g_early
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) ack_q <= '0;
          else if (work_acc || all_done_w || !fepv[PW] || fepr[PW]) ack_q <= '0;
          else ack_q <= ack_q | (pending & credit);
        end
      end else begin : g_atomic
        assign ack_q = '0;
      end
      // producer never pops -> its pop-side inputs are dead.
      assign fepa[PW] = 1'b0;  assign fepi[PW] = '0;
      // producer's clip-ring safety (its S_CLP_WAIT): unsafe while any
      // consumer FIFO still holds a clip descriptor (fq_clip) or ANY engine
      // is fetching clip varyings out of the shared clp page (fecr =
      // fe_clp_rd_o).  Matches the legacy ~|(fq_clip | fecr) aggregate —
      // i_geom_fe's own fecr[PW] is constant 0 (it writes, never reads,
      // clip varyings) so folding it in is harmless.
      assign feps[PW] = ~((|fq_clip) | (|fecr));
      for (genvar p = 0; p < PW; p++) begin : g_fq
        // consumers never push (fe_prim_rdy_i) nor clip-gate
        // (fe_peers_clp_safe_i) — both inputs are dead on PixBeMode pipes.
        assign fepr[p] = 1'b1;
        assign feps[p] = 1'b1;
        wire pop_q = fepp[p]; // derived from registered count, not ready
        // An already-retired/faulted consumer (seen_q[p]) auto-grants credit
        // and drops incoming pushes so i_geom_fe never deadlocks in S_PR_PUSH
        // or S_CLP_WAIT after a peer FS fault.
        assign credit[p] = seen_q[p] || (fq_n[p] != (PtrW+1)'(Depth)) ||
                           (PrimEarlyEn && pop_q);
        wire push_q = !seen_q[p] && fepv[PW] && pending[p] &&
                      (PrimEarlyEn ? credit[p] : fepr[PW]);
        wire [PtrW-1:0] tail = fq_h[p] + fq_n[p][PtrW-1:0];
        assign fepa[p] = fq_n[p] != '0;
        assign fepi[p] = fq_d[p][fq_h[p]];
        // Protect queued clip references; fecr covers the pop edge.
        always_comb begin
          fq_clip[p] = 1'b0;
          for (int i = 0; i < Depth; i++) begin
            logic [PtrW-1:0] distance;
            distance = PtrW'(i) - fq_h[p];
            if ({1'b0, distance} < fq_n[p] && fq_d[p][i].clip) fq_clip[p] = 1'b1;
          end
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            fq_n[p] <= '0; fq_h[p] <= '0; fq_d[p] <= '{default:'0};
          end else if (work_acc || all_done_w || dn[p]) begin
            fq_n[p] <= '0; fq_h[p] <= '0;
          end else begin
            // At full occupancy tail == head. Pop reads the old descriptor
            // before the edge replaces it, leaving count unchanged.
            if (push_q) fq_d[p][tail] <= fepo[PW];
            if (pop_q) fq_h[p] <= fq_h[p] + 1'b1;
            if (push_q && !pop_q) fq_n[p] <= fq_n[p] + 1'b1;
            if (pop_q && !push_q) fq_n[p] <= fq_n[p] - 1'b1;
          end
        end
        // pragma translate_off
        assert property (@(posedge clk_i) disable iff (!rst_ni)
          push_q |-> !ack_q[p] && (pop_q || fq_n[p] < (PtrW+1)'(Depth)));
        assert property (@(posedge clk_i) disable iff (!rst_ni)
          fepv[PW] && fepr[PW] && targets[p] && !seen_q[p] |-> (push_q ^ ack_q[p]));
        // pragma translate_on
      end

      // ---- aggregated outputs -----------------------------------------
      assign busy_o = |bsy;
      // stat_o {pixwr,tris,busy} and qry_stat_o {fs_inv,occ,ia_prim,
      // ia_vtx}: sum the per-engine 32-bit fields over all NE engines
      // (i_geom_fe included).  ia_vtx/ia_prim stay counted on PipeId==0
      // inside the engines — i_geom_fe counts every draw's vertex fetch and
      // broadcastable ia_prim, pixel pipe 0 counts non-broadcastable
      // ia_prim — so the sums equal the true draw totals exactly once.
      logic [31:0] stat_b, stat_t, stat_p;
      logic [31:0] qry_iv, qry_ip, qry_oc, qry_fi;
      always_comb begin
        stat_b = '0; stat_t = '0; stat_p = '0;
        qry_iv = '0; qry_ip = '0; qry_oc = '0; qry_fi = '0;
        for (int p = 0; p < NE; p++) begin
          stat_b += stt[p][31:0];
          stat_t += stt[p][63:32];
          stat_p += stt[p][95:64];
          qry_iv += qst[p][31:0];
          qry_ip += qst[p][63:32];
          qry_oc += qst[p][95:64];
          qry_fi += qst[p][127:96];
        end
      end
      assign stat_o = {stat_p, stat_t, stat_b};
      assign qry_stat_o = {qry_fi, qry_oc, qry_ip, qry_iv};
      // scratch: the producer engine's record carve base marks the shared
      // on-chip window (it owns the front-end vertex/clip records every
      // pixel pipe reads); the consumers' carves fall through to the
      // normal aperture path.  PROD==PW for GeomFeEn, ==0 for legacy.
      assign scratch_base_o = scr[PROD];
      assign scratch_valid_o = scrv[PROD];

      // ================= done aggregation =============================
      // Each engine pulses done_o once; done_o pulses the cycle the last
      // engine reports (all_done_w), done_pl_o carries the first fault
      // payload seen across the whole set — including the completing
      // cycle's dones, merged combinationally because the registered
      // trackers reset on the same edge.  NE-wide (i_geom_fe included).
      logic           err_q, have_q;
      apu_sh_done_t   acc_q;
      logic [31:0]    wid_q, rob_q, rob_now;
      assign done_o = all_done_w;

      apu_sh_done_t   dn_err_pl;
      logic           dn_err_v, dn_wid_v;
      logic [31:0]    dn_wid;
      always_comb begin
        rob_now   = '0;
        dn_err_v  = 1'b0; dn_err_pl = '0;
        dn_wid_v  = 1'b0; dn_wid    = '0;
        for (int p = 0; p < NE; p++) begin
          if (dn[p]) begin
            rob_now += dpl[p].robust;
            if (!dn_wid_v) begin dn_wid = dpl[p].work_id; dn_wid_v = 1'b1; end
            if (!dn_err_v && (dpl[p].code != APU_SH_DONE_OK)) begin
              dn_err_pl = dpl[p]; dn_err_v = 1'b1;
            end
          end
        end
      end

      wire            eff_err = err_q | dn_err_v;
      wire  [31:0]    eff_rob = rob_q + rob_now;
      wire  [31:0]    eff_wid = have_q ? wid_q : dn_wid;
      assign done_pl_o = eff_err
                        ? (err_q ? acc_q : dn_err_pl)
                        : '{code: APU_SH_DONE_OK, wave: '0, pc: '0,
                           robust: eff_rob, work_id: eff_wid};

      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          seen_q  <= '0;
          err_q   <= 1'b0;
          have_q  <= 1'b0;
          acc_q   <= '0;
          wid_q   <= '0;
          rob_q   <= '0;
        end else if (work_acc || all_done_w) begin
          seen_q  <= '0;
          err_q   <= 1'b0;
          have_q  <= 1'b0;
          acc_q   <= '0;
          wid_q   <= '0;
          rob_q   <= '0;
        end else begin
          if (|dn) begin
            if (!err_q)
              for (int p = 0; p < NE; p++)
                if (dn[p] && (dpl[p].code != APU_SH_DONE_OK)) begin
                  err_q <= 1'b1;
                  acc_q <= dpl[p];
                end
            if (!have_q)
              for (int p = 0; p < NE; p++)
                if (dn[p]) begin
                  wid_q  <= dpl[p].work_id;
                  have_q <= 1'b1;
                end
            rob_q <= rob_q + rob_now;
          end
          seen_q <= seen_nxt;
        end
      end

      // ================= sh_work arbitration ===========================
      // NE requesters (PW pixel pipes' FS waves + i_geom_fe's VS waves).
      // deferred round-robin mask LUT shared by both dispatch modes.
      logic [NE-1:0] sh_hi_mask_lut [NE];
      always_comb begin
        for (int k = 0; k < NE; k++)
          sh_hi_mask_lut[k] = (k == NE - 1) ? {NE{1'b1}}
                                            : ({NE{1'b1}} << (k + 1));
      end

      if (ShMultiInflight) begin : g_sh_tag
        // per-engine tagged multi-inflight (same discipline as g_multi,
        // widened to NE engines / CIDW-bit tags).
        logic [NE-1:0]   pipe_sh_inflight_q;
        logic            disp_pend_q;
        logic [CIDW-1:0] disp_owner_q;
        logic [NE-1:0]   sh_hi_mask_q;
        wire  [CIDW-1:0] sh_done_pipe = sh_done_tag_i[CIDW-1:0];

        wire [NE-1:0] disp_own_m = disp_pend_q
                                   ? (NE'(1) << disp_owner_q) : '0;
        wire [NE-1:0] sh_elig_v  = shv & ~pipe_sh_inflight_q & ~disp_own_m;
        wire [NE-1:0] sh_hi_v    = sh_elig_v & sh_hi_mask_q;
        wire          sh_any_hi  = |sh_hi_v;
        wire  [6:0]   sh_ctz_hi  = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_hi_v));
        wire  [6:0]   sh_ctz_lo  = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_elig_v));
        wire  [CIDW-1:0] sh_gnt  = sh_any_hi ? sh_ctz_hi[CIDW-1:0]
                                            : sh_ctz_lo[CIDW-1:0];
        wire  [CIDW-1:0] sh_sel  = disp_pend_q ? disp_owner_q : sh_gnt;

        assign sh_work_valid_o = disp_pend_q;
        assign sh_work_tag_o   = {{(4-CIDW){1'b0}}, sh_sel};
        assign sh_ctype_o = shct[sh_sel];
        assign sh_imm_o   = shim[sh_sel];
        assign sh_slot_o  = shsl[sh_sel];
        assign sh_desc_o  = shde[sh_sel];
        assign sh_push_n_o = shpn[sh_sel];
        assign sh_push_o  = shps[sh_sel];

        always_comb begin
          for (int p = 0; p < NE; p++) begin
            shr[p]   = (disp_pend_q && (disp_owner_q == CIDW'(p)) &&
                        sh_work_ready_i) ? 1'b1 : 1'b0;
            shdn[p]  = sh_done_i && (sh_done_pipe == CIDW'(p));
            shdpl[p] = shdn[p] ? sh_done_pl_i : '0;
          end
        end

        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            disp_pend_q        <= 1'b0;
            disp_owner_q       <= '0;
            pipe_sh_inflight_q <= '0;
            sh_hi_mask_q       <= '1;
          end else begin
            if (!disp_pend_q && |sh_elig_v) begin
              disp_pend_q  <= 1'b1;
              disp_owner_q <= sh_gnt;
            end else if (disp_pend_q && sh_work_ready_i) begin
              pipe_sh_inflight_q[disp_owner_q] <= 1'b1;
              disp_pend_q  <= 1'b0;
              sh_hi_mask_q <= sh_hi_mask_lut[disp_owner_q];
            end
            if (sh_done_i)
              pipe_sh_inflight_q[sh_done_pipe] <= 1'b0;
          end
        end
      end else begin : g_sh_lock
        // single-owner lock (ShMultiInflight = 0 A/B), NE-wide.
        logic [NE-1:0] sh_hi_mask_q;
        wire  [NE-1:0] sh_req_v = shv;
        wire  [NE-1:0] sh_hi_v  = sh_req_v & sh_hi_mask_q;
        wire           sh_any_hi = |sh_hi_v;
        wire  [6:0]    sh_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_hi_v));
        wire  [6:0]    sh_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(sh_req_v));
        wire  [CIDW-1:0] sh_gnt  = sh_any_hi ? sh_ctz_hi[CIDW-1:0]
                                            : sh_ctz_lo[CIDW-1:0];
        logic          sh_pend_q;
        logic [CIDW-1:0] sh_owner_q;
        wire  [CIDW-1:0] sh_sel   = sh_pend_q ? sh_owner_q : sh_gnt;
        wire  [CIDW-1:0] sh_done_pipe = sh_done_tag_i[CIDW-1:0];

        assign sh_work_valid_o = !sh_pend_q && |sh_req_v;
        assign sh_work_tag_o   = {{(4-CIDW){1'b0}}, sh_sel};
        assign sh_ctype_o = shct[sh_sel];
        assign sh_imm_o   = shim[sh_sel];
        assign sh_slot_o  = shsl[sh_sel];
        assign sh_desc_o  = shde[sh_sel];
        assign sh_push_n_o = shpn[sh_sel];
        assign sh_push_o  = shps[sh_sel];

        always_comb begin
          for (int p = 0; p < NE; p++) begin
            shr[p]   = (!sh_pend_q && |sh_req_v && (sh_gnt == CIDW'(p)))
                       ? sh_work_ready_i : 1'b0;
            shdn[p]  = (sh_pend_q && (sh_owner_q == CIDW'(p)) &&
                        (sh_done_pipe == CIDW'(p)))
                       ? sh_done_i : 1'b0;
            shdpl[p] = (sh_pend_q && (sh_owner_q == CIDW'(p)))
                       ? sh_done_pl_i : '0;
          end
        end

        wire sh_issue_w = !sh_pend_q && |sh_req_v && sh_work_ready_i;
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            sh_pend_q  <= 1'b0;
            sh_owner_q <= '0;
          end else if (sh_issue_w) begin
            sh_pend_q  <= 1'b1;
            sh_owner_q <= sh_gnt;
          end else if (sh_pend_q && sh_done_i) begin
            sh_pend_q <= 1'b0;
          end
        end

        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        sh_hi_mask_q <= '1;
          else if (sh_pend_q) sh_hi_mask_q <= sh_hi_mask_lut[sh_owner_q];
        end
      end

      // ================= mp_req aggregation ============================
      // NE requesters (PW pixel pipes + i_geom_fe).  i_geom_fe only reads
      // vertex/index buffers and writes VS output to vso — it shares mp
      // aperture port 0 with pixel pipe 0 via a 2:1 burst-lock arbiter
      // (spec: "lightweight 2:1 RR onto mp[0]").  When MpPorts==PW the
      // remaining PW-1 ports are dedicated 1:1 to pixel pipes 1..PW-1;
      // any other MpPorts falls back to a single NE-wide shared arbiter on
      // port 0 (correct, just less parallel — GeomFeEn is opt-in).
      if (MpPorts == PW) begin : g_mp_ded
        // ports 1..PW-1: dedicated 1:1 to pixel engines 1..PW-1; port 0 is
        // the 2:1 burst-lock {engine0, i_geom_fe(PW)} below.  One always_comb
        // covers every NE engine's ready/response inputs so no bit is left
        // unassigned.
        for (genvar j = 1; j < PW; j++) begin : g_mpd
          assign mp_req_valid_o[j] = mpv[j];
          assign mp_req_o[j]       = mpre[j];
        end
        // ---- port 0: 2:1 burst-lock {pixel engine0, i_geom_fe(PW)} ------
        // slot 0 = engine 0, slot 1 = engine PW.  Ownership is held from
        // the first accepted beat until the last-flagged response, so a
        // multi-beat burst is never interleaved; fair RR alternates.
        logic        mp0_pend_q, mp0_own_q, mp0_rr_q;
        wire         mp0_any    = mpv[0] | mpv[PW];
        // combinational grant (only used while !mp0_pend_q)
        wire         mp0_gnt_fe = mpv[PW] & (mp0_rr_q | ~mpv[0]);
        wire         mp0_sel_fe = mp0_pend_q ? mp0_own_q : mp0_gnt_fe;
        assign mp_req_valid_o[0] = mp0_pend_q
                                ? (mp0_own_q ? mpv[PW] : mpv[0])
                                : (mp0_any ? (mp0_gnt_fe ? mpv[PW] : mpv[0])
                                           : 1'b0);
        assign mp_req_o[0]       = mp0_sel_fe ? mpre[PW] : mpre[0];
        always_comb begin
          // dedicated ports 1..PW-1 -> engines 1..PW-1 (pure 1:1)
          for (int j = 1; j < PW; j++) begin
            mpr[j]  = mp_req_ready_i[j];
            mpsv[j] = mp_rsp_valid_i[j];
            mpsp[j] = mp_rsp_i[j];
          end
          // port 0 -> engine0 (sel_fe==0) / i_geom_fe (sel_fe==1)
          mpr[0]   = mp_req_ready_i[0] && !mp0_sel_fe &&
                     (mp0_pend_q || mp0_any);
          mpr[PW]  = mp_req_ready_i[0] &&  mp0_sel_fe &&
                     (mp0_pend_q || mp0_any);
          mpsv[0]  = (mp0_pend_q && !mp0_own_q) ? mp_rsp_valid_i[0] : 1'b0;
          mpsv[PW] = (mp0_pend_q &&  mp0_own_q) ? mp_rsp_valid_i[0] : 1'b0;
          mpsp[0]  = (mp0_pend_q && !mp0_own_q) ? mp_rsp_i[0] : '0;
          mpsp[PW] = (mp0_pend_q &&  mp0_own_q) ? mp_rsp_i[0] : '0;
        end
        wire mp0_issue = !mp0_pend_q && mp0_any && mp_req_ready_i[0];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            mp0_pend_q <= 1'b0; mp0_own_q <= 1'b0; mp0_rr_q <= 1'b0;
          end else if (mp0_issue) begin
            mp0_pend_q <= 1'b1; mp0_own_q <= mp0_gnt_fe;
            mp0_rr_q   <= ~mp0_gnt_fe;
          end else if (mp0_pend_q && mp_rsp_valid_i[0] &&
                       mp_rsp_i[0].last) begin
            mp0_pend_q <= 1'b0;
          end
        end
      end else begin : g_mp_sh
        // ---- fallback: all NE engines share aperture port 0 ------------
        // Same fair round-robin NR1 burst-lock as g_multi's g_mp_sh, widened
        // to NE requesters; ports 1..MpPorts-1 stay idle.
        logic [NE-1:0] mp_hi_mask_q;
        wire  [NE-1:0] mp_hi_v  = mpv & mp_hi_mask_q;
        wire           mp_any_hi = |mp_hi_v;
        wire  [6:0]    mp_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(mp_hi_v));
        wire  [6:0]    mp_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(mpv));
        wire  [CIDW-1:0] mp_gnt  = mp_any_hi ? mp_ctz_hi[CIDW-1:0]
                                            : mp_ctz_lo[CIDW-1:0];
        logic            mp_pend_q;
        logic [CIDW-1:0] mp_owner_q;
        wire  [CIDW-1:0] mp_sel   = mp_pend_q ? mp_owner_q : mp_gnt;
        wire             mp_any   = |mpv;

        assign mp_req_valid_o[0] = mp_pend_q ? mpv[mp_owner_q]
                                          : (mp_any ? mpv[mp_gnt] : 1'b0);
        assign mp_req_o[0]       = mpre[mp_sel];

        always_comb begin
          for (int p = 0; p < NE; p++) begin
            mpr[p]  = (mp_req_ready_i[0] && (mp_sel == CIDW'(p)) &&
                       (mp_pend_q || mp_any)) ? 1'b1 : 1'b0;
            mpsv[p] = (mp_pend_q && (mp_owner_q == CIDW'(p)))
                      ? mp_rsp_valid_i[0] : 1'b0;
            mpsp[p] = (mp_pend_q && (mp_owner_q == CIDW'(p)))
                      ? mp_rsp_i[0] : '0;
          end
        end

        wire mp_issue_w = !mp_pend_q && mp_any && mp_req_ready_i[0];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            mp_pend_q  <= 1'b0;
            mp_owner_q <= '0;
          end else if (mp_issue_w) begin
            mp_pend_q  <= 1'b1;
            mp_owner_q <= mp_gnt;
          end else if (mp_pend_q && mp_rsp_valid_i[0] &&
                       mp_rsp_i[0].last) begin
            mp_pend_q <= 1'b0;
          end
        end

        logic [NE-1:0] mp_hi_mask_lut [NE];
        always_comb begin
          for (int k = 0; k < NE; k++)
            mp_hi_mask_lut[k] = (k == NE - 1) ? {NE{1'b1}}
                                              : ({NE{1'b1}} << (k + 1));
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        mp_hi_mask_q <= '1;
          else if (mp_pend_q) mp_hi_mask_q <= mp_hi_mask_lut[mp_owner_q];
        end

        for (genvar q = 1; q < MpPorts; q++) begin : g_mps_idle
          assign mp_req_valid_o[q] = 1'b0;
          assign mp_req_o[q]       = '0;
        end
      end

      // ============ rop_mp_req aggregation (CS-2c) =====================
      // Only the PW pixel engines rasterize -> only they have a ROP
      // write-combiner (i_geom_fe's RopWcEn==0 -> ropv[PW] is constant 0).
      // Mirror the mp map over the PW pixel engines.
      if (MpPorts == PW) begin : g_rop_ded
        always_comb begin
          ropr[PW] = 1'b1;
          roprspv[PW] = 1'b0;
          roprsp[PW] = '0;
          for (int p = 0; p < PW; p++) begin
            ropr[p]    = rop_mp_req_ready_i[p];
            roprspv[p] = rop_mp_rsp_valid_i[p];
            roprsp[p]  = rop_mp_rsp_i[p];
          end
        end
        for (genvar p = 0; p < PW; p++) begin : g_ropd
          assign rop_mp_req_valid_o[p] = ropv[p];
          assign rop_mp_req_o[p]       = ropreq[p];
        end
      end else begin : g_rop_sh
        // fallback: PW pixel engines share rop aperture port 0.
        logic [PW-1:0] rop_hi_mask_q;
        wire  [PW-1:0] rop_hi_v  = ropv[PW-1:0] & rop_hi_mask_q;
        wire           rop_any_hi = |rop_hi_v;
        wire  [6:0]    rop_ctz_hi = g6lc_apu_bitops_pkg::f_ctz64(64'(rop_hi_v));
        wire  [6:0]    rop_ctz_lo = g6lc_apu_bitops_pkg::f_ctz64(64'(ropv[PW-1:0]));
        wire  [CIDW-1:0] rop_gnt  = rop_any_hi ? rop_ctz_hi[CIDW-1:0]
                                              : rop_ctz_lo[CIDW-1:0];
        logic            rop_pend_q;
        logic [CIDW-1:0] rop_owner_q;
        wire  [CIDW-1:0] rop_sel   = rop_pend_q ? rop_owner_q : rop_gnt;
        wire             rop_any   = |ropv[PW-1:0];

        assign rop_mp_req_valid_o[0] = rop_pend_q ? ropv[rop_owner_q]
                                          : (rop_any ? ropv[rop_gnt] : 1'b0);
        assign rop_mp_req_o[0]       = ropreq[rop_sel];

        always_comb begin
          for (int p = 0; p < NE; p++) begin
            if (p == PW) begin
              // i_geom_fe: no ROP write-combiner -> dead inputs, tie
              ropr[p]    = 1'b1;
              roprspv[p] = 1'b0;
              roprsp[p]  = '0;
            end else begin
              ropr[p]    = (rop_mp_req_ready_i[0] && (rop_sel == CIDW'(p)) &&
                          (rop_pend_q || rop_any)) ? 1'b1 : 1'b0;
              roprspv[p] = (rop_pend_q && (rop_owner_q == CIDW'(p)))
                           ? rop_mp_rsp_valid_i[0] : 1'b0;
              roprsp[p]  = (rop_pend_q && (rop_owner_q == CIDW'(p)))
                           ? rop_mp_rsp_i[0] : '0;
            end
          end
        end

        wire rop_issue_w = !rop_pend_q && rop_any && rop_mp_req_ready_i[0];
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            rop_pend_q  <= 1'b0;
            rop_owner_q <= '0;
          end else if (rop_issue_w) begin
            rop_pend_q  <= 1'b1;
            rop_owner_q <= rop_gnt;
          end else if (rop_pend_q && rop_mp_rsp_valid_i[0] &&
                       rop_mp_rsp_i[0].last) begin
            rop_pend_q <= 1'b0;
          end
        end

        logic [PW-1:0] rop_hi_mask_lut [PW];
        always_comb begin
          for (int k = 0; k < PW; k++)
            rop_hi_mask_lut[k] = (k == PW - 1) ? {PW{1'b1}}
                                              : ({PW{1'b1}} << (k + 1));
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)        rop_hi_mask_q <= '1;
          else if (rop_pend_q) rop_hi_mask_q <= rop_hi_mask_lut[rop_owner_q];
        end

        for (genvar q = 1; q < MpPorts; q++) begin : g_rops_idle
          assign rop_mp_req_valid_o[q] = 1'b0;
          assign rop_mp_req_o[q]       = '0;
        end
      end

      // ================= pg_req arbitration ============================
      // One outstanding ALLOC_PRIV cluster-wide over all NE engines
      // (i_geom_fe carves its vertex-cache window too).  Lowest-set
      // priority pointer; hold until the completion is consumed.
      logic            pg_pend_q;
      logic [CIDW-1:0] pg_owner_q;
      wire  [6:0]     pg_ctz = g6lc_apu_bitops_pkg::f_ctz64(64'(pgv));
      wire  [CIDW-1:0] pg_gnt = pg_ctz[CIDW-1:0];
      wire             pg_any = |pgv;
      assign pg_req_valid_o = pg_pend_q ? pgv[pg_owner_q]
                                       : (pg_any ? pgv[pg_gnt] : 1'b0);
      assign pg_req_o       = pgre[pg_pend_q ? pg_owner_q : pg_gnt];
      assign pg_cpl_ready_o = pg_pend_q ? pgcr[pg_owner_q] : 1'b0;

      always_comb begin
        for (int p = 0; p < NE; p++) begin
          pgr[p]  = (pg_req_ready_i && !pg_pend_q && pg_any &&
                     (pg_gnt == CIDW'(p))) ? 1'b1 : 1'b0;
          pgcv[p] = (pg_pend_q && (pg_owner_q == CIDW'(p)))
                    ? pg_cpl_valid_i : 1'b0;
          pgcpl[p] = (pg_pend_q && (pg_owner_q == CIDW'(p)))
                     ? pg_cpl_i : '0;
        end
      end

      wire pg_issue_w = !pg_pend_q && pg_any && pg_req_ready_i;
      wire pg_done_w  = pg_pend_q && pg_cpl_valid_i && pg_cpl_ready_o;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          pg_pend_q  <= 1'b0;
          pg_owner_q <= '0;
        end else if (pg_issue_w) begin
          pg_pend_q  <= 1'b1;
          pg_owner_q <= pg_gnt;
        end else if (pg_done_w) begin
          pg_pend_q <= 1'b0;
        end
      end
    end
  end
endmodule
