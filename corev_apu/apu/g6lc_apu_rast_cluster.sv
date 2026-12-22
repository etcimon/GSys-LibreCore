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
  // number of parallel raster pipes: 1 (pass-through), 2 or 4.
  parameter int unsigned      RastPipes       = 1,
  // Wave-7C memory ports: 1 = all pipes share one arbitrated aperture
  // port (backward compatible — [0:0] connects to a scalar port); or
  // RastPipes = each pipe owns a dedicated aperture port (zero cluster
  // arbitration).  Any other value falls back to the shared single port.
  parameter int unsigned      MpPorts         = 1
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
  output logic [MpPorts-1:0]        mp_req_valid_o,
  input  logic [MpPorts-1:0]        mp_req_ready_i,
  output apu_mp_req_t [MpPorts-1:0] mp_req_o,
  input  logic [MpPorts-1:0]        mp_rsp_valid_i,
  input  apu_mp_rsp_t [MpPorts-1:0] mp_rsp_i,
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
    assign mp_req_valid_o = 1'b0; assign mp_req_o = '0;
    assign pg_req_valid_o = 1'b0; assign pg_req_o = '0;
    assign pg_cpl_ready_o = 1'b0;
    assign busy_o = 1'b0;
    assign scratch_base_o = '0; assign scratch_valid_o = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | work_valid_i |
                    (|work_i) | (|rd_i) | (|desc_i) | (|push_n_i) |
                    (|push_i) | sh_work_ready_i | sh_done_i |
                    (|sh_done_pl_i) | sh_drain_i |
                    mp_req_ready_i | mp_rsp_valid_i |
                    (|mp_rsp_i) | pg_req_ready_i | pg_cpl_valid_i |
                    (|pg_cpl_i);
  end else begin : gen_on

    // Per-pipe handshake/result nets.  Pure broadcast inputs (work_i,
    // rd_i, desc_i, push_*, sh_drain_i, clk/rst/testmode) connect to every
    // pipe directly; only directional handshake and result signals are
    // per-pipe.  PW clamps RastPipes to >=1 so the generate loop and the
    // single-pipe path share one structure.
    localparam int unsigned PW   = (RastPipes <= 1) ? 1 : RastPipes;
    localparam int unsigned CIDW = $clog2(PW);

    logic [PW-1:0]            wv, wr, dn;
    logic [PW-1:0]            shv, shr, shsl, shpn, shdn;
    logic [PW-1:0]            mpv, mpr, mpsv, pgv, pgr, pgcv, pgcr;
    logic [PW-1:0]            bsy, scrv;
    apu_sh_done_t             dpl    [PW];
    logic [31:0]              shct   [PW];
    logic [7:0][31:0]         shim   [PW];
    apu_sh_desc_t             shde   [PW];
    logic [2047:0]            shps   [PW];
    apu_sh_done_t             shdpl  [PW];
    apu_mp_req_t              mpre   [PW];
    apu_mp_rsp_t              mpsp   [PW];
    apu_vgpages_req_t         pgre   [PW];
    apu_vgpages_cpl_t         pgcpl  [PW];
    logic [95:0]              stt    [PW];
    logic [127:0]             qst    [PW];
    logic [31:0]              scr    [PW];
    // Wave-7 front-end broadcast: only pipe 0's fe_*_o are meaningful
    // (peers drive '0); every pipe's fe_bat_done_o feeds the barrier AND.
    logic [PW-1:0]             febv, fefl, fedc, febd;
    logic [31:0]              fevs   [PW];
    logic [63:0]              febk   [PW];
    logic [5:0]               fenv   [PW];
    // AND of every pipe's fe_bat_done_o — the S_BATSYNC release.  Driven
    // per generate branch (1'b1 for the single-pipe pass-through).
    logic                     fe_all_done;

    for (genvar p = 0; p < PW; p++) begin : g_pipe
      g6lc_apu_rast #(
        .Enable(Enable), .PerfCountersEn(PerfCountersEn),
        .PerfClassEn(PerfClassEn),
        // Wave-7: only pipe 0 runs the gather/VS/TessGs front-end, so the
        // peers get VtxCacheEntries=0 / TessGsEn=0 — pure area saving,
        // their front-end is unreachable via S_FE_WAIT anyway.
        .VtxCacheEntries((p == 0) ? VtxCacheEntries : 0),
        .TileBufEn(TileBufEn), .TessGsEn((p == 0) ? TessGsEn : 1'b0),
        .ClearBurstBeats(ClearBurstBeats), .ScanQuadsPerClk(ScanQuadsPerClk),
        .InterpFmaLanes(InterpFmaLanes), .RopFastEn(RopFastEn),
        .InterpPipeEn(InterpPipeEn), .RopWcEn(RopWcEn),
        .VtxBurstEn(VtxBurstEn),
        .PipeCount(PW), .PipeId(p)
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
        .pg_req_valid_o(pgv[p]), .pg_req_ready_i(pgr[p]), .pg_req_o(pgre[p]),
        .pg_cpl_valid_i(pgcv[p]), .pg_cpl_ready_o(pgcr[p]), .pg_cpl_i(pgcpl[p]),
        .busy_o(bsy[p]), .stat_o(stt[p]), .qry_stat_o(qst[p]),
        .scratch_base_o(scr[p]), .scratch_valid_o(scrv[p]),
        // Wave-7: Pipe 0's fe_*_o broadcast feeds every pipe's fe_*_i
        // (PipeId==0 ignores its own inputs); fe_all_done is the barrier
        // AND, assigned per generate branch below.
        .fe_bat_valid_o(febv[p]), .fe_vso_base_o(fevs[p]),
        .fe_brk_o(febk[p]), .fe_nv_o(fenv[p]),
        .fe_fault_o(fefl[p]), .fe_discard_o(fedc[p]),
        .fe_bat_done_o(febd[p]),
        .fe_bat_valid_i(febv[0]), .fe_vso_base_i(fevs[0]),
        .fe_brk_i(febk[0]), .fe_nv_i(fenv[0]),
        .fe_fault_i(fefl[0]), .fe_discard_i(fedc[0]),
        .fe_all_bat_done_i(fe_all_done));
    end

    // ------------------------------------------------------------------
    // RastPipes <= 1: structural pass-through — every cluster port is a
    // wire to pipe 0.  No arbitration, no aggregation cells.
    // ------------------------------------------------------------------
    if (PW <= 1) begin : g_single
      // Wave-7: single pipe -> front-end broadcast/barrier are dead;
      // release the (unreachable) S_BATSYNC unconditionally.
      assign fe_all_done = 1'b1;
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
      assign shr[0]   = sh_work_ready_i;
      assign shdn[0]  = sh_done_i;
      assign shdpl[0] = sh_done_pl_i;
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
    // RastPipes > 1: broadcast work, arbitrate sh_work / mp_req / pg_req,
    // aggregate done / busy / stat / qry_stat.
    // ------------------------------------------------------------------
    else begin : g_multi
      // ---- work broadcast: all pipes accept the same record together --
      wire all_wr = &wr;
      assign work_ready_o = all_wr;
      for (genvar p = 0; p < PW; p++) begin : g_wv
        assign wv[p] = work_valid_i && all_wr;
      end
      // new work item accepted this cycle -> reset completion tracking
      wire work_acc = work_valid_i && work_ready_o;

      // Wave-7: the batch-end barrier releases only once EVERY pipe is
      // parked at S_BATSYNC (fe_bat_done_o high).
      assign fe_all_done = &febd;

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
      logic [PW-1:0]  seen_q;
      logic           err_q, have_q;
      apu_sh_done_t   acc_q;
      logic [31:0]    wid_q, rob_q, rob_now;
      wire  [PW-1:0]  seen_nxt = seen_q | dn;
      wire            all_done_w = (seen_nxt == {PW{1'b1}});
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
      // Fair round-robin grant; once a wave is accepted the lock is held
      // (sh_pend_q/sh_owner_q) until its sh_done_i returns, and that done
      // is routed strictly to the owner.  sh_drain_i broadcasts to all.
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

      assign sh_work_valid_o = !sh_pend_q && |sh_req_v;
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
          shdn[p]  = (sh_pend_q && (sh_owner_q == CIDW'(p)))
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
      logic [PW-1:0] sh_hi_mask_lut [PW];
      always_comb begin
        for (int k = 0; k < PW; k++)
          sh_hi_mask_lut[k] = (k == PW - 1) ? {PW{1'b1}}
                                            : ({PW{1'b1}} << (k + 1));
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni)        sh_hi_mask_q <= '1;
        else if (sh_pend_q) sh_hi_mask_q <= sh_hi_mask_lut[sh_owner_q];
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
  end
endmodule
