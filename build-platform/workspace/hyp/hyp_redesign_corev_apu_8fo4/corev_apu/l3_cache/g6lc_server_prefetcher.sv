// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Server-ready multi-stream + next-line prefetcher at the L2/L3 miss boundary.
//
// Observes demand misses (line-aligned addresses) and generates prefetch
// requests for:
//   1. Next-line(s) at ServerPfDistance
//   2. Stride continuation when a stream is trained
//
// Prefetch traffic is merged onto the memory AXI master via a simple arbiter
// (demand always wins). When Enable=0 this is a pure AXI identity.

module g6lc_server_prefetcher #(
    parameter bit          Enable        = 1'b1,
    parameter int unsigned NR_STREAMS    = 4,
    parameter int unsigned PF_DISTANCE   = 2,   // lines ahead
    parameter int unsigned LINE_BYTES    = 64,
    parameter int unsigned AXI_ADDR_WIDTH = 64,
    parameter int unsigned AXI_DATA_WIDTH = 64,
    parameter int unsigned AXI_ID_WIDTH   = 4,
    parameter int unsigned AXI_USER_WIDTH = 1,
    parameter type axi_req_t  = logic,
    parameter type axi_resp_t = logic
) (
    input  logic     clk_i,
    input  logic     rst_ni,
    // From upper level (L2 or L3 master toward memory)
    input  axi_req_t  up_req_i,
    output axi_resp_t up_resp_o,
    // Toward DRAM
    output axi_req_t  dn_req_o,
    input  axi_resp_t dn_resp_i,
    // Observability
    output logic      pf_issue_o,
    output logic      pf_train_o
);

  if (!Enable) begin : gen_off
    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_server_prefetcher  region=6427  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: st_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to st_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     st_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node22873 c=3.50 slack=0.00 */
//     /* node22874 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_server_prefetcher  region=6432  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: pf_addr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to pf_addr_q
// order expect: pf_ot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to pf_ot_q
// order expect: pf_pending_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to pf_pending_q
// order expect: up_pfid_ot_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to up_pfid_ot_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     pf_addr_q <= …; // sv-timing: cycle 1/1 on clk_i
//     pf_ot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     pf_pending_q <= …; // sv-timing: cycle 1/1 on clk_i
//     up_pfid_ot_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node22889 c=3.50 slack=0.00 */
//     /* node22890 c=3.50 slack=0.00 */
//     /* node22891 c=3.50 slack=0.00 */
//     /* node22892 c=3.50 slack=0.00 */
//     /* node22893 c=3.50 slack=0.00 */
//     /* node22894 c=3.50 slack=0.00 */
//     /* node22895 c=3.50 slack=0.00 */
//     /* node22896 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// sv-timing: origin <src>/corev_apu/l3_cache/g6lc_server_prefetcher.sv:86:15 edit=650
  // relocation t1_balance_mux; balance_mux credit path 16737 node 22859 exclusive residual 67.8->33.9 (latency-neutral) extras=0
// sv-timing: origin <src>/corev_apu/l3_cache/g6lc_server_prefetcher.sv:86:15 edit=657
  // relocation t1_balance_mux; balance_mux credit path 16712 node 22859 exclusive residual 54.8->27.4 (latency-neutral) extras=0
// sv-timing: origin <src>/corev_apu/l3_cache/g6lc_server_prefetcher.sv:86:15 edit=664
  // relocation t1_balance_mux; balance_mux credit path 16713 node 22859 exclusive residual 54.8->27.4 (latency-neutral) extras=0
  // END sv-timing auto-correct (balance_mux rewrite)
assign dn_req_o  = up_req_i;
    assign up_resp_o = dn_resp_i;
    assign pf_issue_o = 1'b0;
    assign pf_train_o = 1'b0;
  end else begin : gen_pf

    localparam int unsigned OFF = $clog2(LINE_BYTES);

    typedef struct packed {
      logic                      valid;
      logic [AXI_ADDR_WIDTH-1:0] addr;      // last demand line
      // A136 registered expected next address (addr + stride) and pre-scaled
      // prefetch stride (stride * PF_DISTANCE) so match->issue->pf_addr has
      // zero multiply on the critical path.
      logic [AXI_ADDR_WIDTH-1:0] exp_addr;
      logic signed [31:0]        stride;    // bytes
      logic signed [AXI_ADDR_WIDTH-1:0] pf_stride; // stride * PF_DISTANCE
      logic [2:0]                conf;      // train confidence
    } stream_t;

    stream_t [NR_STREAMS-1:0] st_q, st_d;
    logic [NR_STREAMS-1:0] match_s, retrain_s, hit_stream, alloc_oh;
    logic signed [31:0]    delta_s [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] hit_pf_addr [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] alloc_pf_addr;
    logic any_hit, any_free;
    logic train, issue;
    logic [AXI_ADDR_WIDTH-1:0] pf_addr, demand_line;
    logic demand_ar;
    // 1-cycle speculative training tap off the demand AR channel: demand AR
    // still bypasses at 0 cycles directly to dn_req_o, while stream matching
    // runs off registered inputs (breaking the cross-module cluster->pf cone).
    logic                      tr_ar_q;
    logic [AXI_ADDR_WIDTH-1:0] tr_line_q;

    assign demand_ar = up_req_i.ar_valid;
    assign demand_line = {up_req_i.ar.addr[AXI_ADDR_WIDTH-1:OFF], {OFF{1'b0}}};

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        tr_ar_q   <= 1'b0;
        tr_line_q <= '0;
      end else begin
        tr_ar_q   <= demand_ar;
        tr_line_q <= demand_line;
      end
    end

    // Precompute first free stream slot purely from st_q flops (independent of
    // demand match) and the next-line alloc prefetch address in parallel.
    logic [NR_STREAMS-1:0] inv_v_s;
    for (genvar gs = 0; gs < NR_STREAMS; gs++) begin : gen_alloc_oh
      assign inv_v_s[gs] = !st_q[gs].valid;
      if (gs == 0) begin : gen_s0
        assign alloc_oh[0] = inv_v_s[0];
      end else begin : gen_sn
        assign alloc_oh[gs] = inv_v_s[gs] && !(|inv_v_s[gs-1:0]);
      end
    end
    assign any_free      = |inv_v_s;
    assign alloc_pf_addr = tr_line_q + AXI_ADDR_WIDTH'(LINE_BYTES * PF_DISTANCE);

    localparam bit PF_DIST_POW2 = (PF_DISTANCE > 0) && ((PF_DISTANCE & (PF_DISTANCE - 1)) == 0);
    localparam int unsigned PF_DIST_SH = (PF_DISTANCE <= 1) ? 0 : $clog2(PF_DISTANCE);

    logic [AXI_ADDR_WIDTH-1:0] match_exp_s [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] retrain_exp_s [NR_STREAMS];
    logic signed [AXI_ADDR_WIDTH-1:0] retrain_pf_str_s [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] alloc_exp_addr;
    assign alloc_exp_addr = tr_line_q + AXI_ADDR_WIDTH'(LINE_BYTES);

    // Relaxed 2-cycle staged retrain: cycle T captures pre-sign-extended 64-bit
    // delta + base line into rt_pend_q/rt_d_q/rt_line_q (eliminating the 21.5-FO4
    // 32-load sign-bit broadcast on rt_ext); cycle T+1 computes pf_stride & exp_addr.
    logic [NR_STREAMS-1:0] hit_issue_s;
    logic [NR_STREAMS-1:0] rt_pend_q;
    logic signed [AXI_ADDR_WIDTH-1:0] rt_d_q [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] rt_line_q [NR_STREAMS];
    logic signed [AXI_ADDR_WIDTH-1:0] rt_pf_str_s [NR_STREAMS];
    logic [AXI_ADDR_WIDTH-1:0] rt_exp_s [NR_STREAMS];
    localparam int unsigned ACHUNKS = (AXI_ADDR_WIDTH + 15) / 16;
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_match_eval
      logic signed [31:0]               d_s;
      logic signed [AXI_ADDR_WIDTH-1:0] str_ext;
      logic [ACHUNKS-1:0]               exp_eq_c;
      logic                             addr32_ne, raw_retrain_s;
      for (genvar gc = 0; gc < ACHUNKS; gc++) begin : gen_exp_eq
        localparam int unsigned LO = gc * 16;
        localparam int unsigned HI = ((LO + 15) < AXI_ADDR_WIDTH) ? (LO + 15) : (AXI_ADDR_WIDTH - 1);
        assign exp_eq_c[gc] = (tr_line_q[HI:LO] == st_q[s].exp_addr[HI:LO]);
      end
      assign addr32_ne     = (tr_line_q[15:0]  != st_q[s].addr[15:0]) ||
                             (tr_line_q[31:16] != st_q[s].addr[31:16]);
      assign d_s           = signed'(tr_line_q[31:0] - st_q[s].addr[31:0]);
      assign delta_s[s]    = d_s;
      assign match_s[s]    = st_q[s].valid && !rt_pend_q[s] && (&exp_eq_c);
      assign raw_retrain_s = st_q[s].valid && addr32_ne && (st_q[s].conf < 3'd2);
      assign retrain_s[s]  = !match_s[s] && raw_retrain_s;
      // Boolean absorption: match_s | (!match_s & raw_retrain_s) === match_s | raw_retrain_s
      // (removes !match_s -> retrain_s hop off hit_stream / any_hit / issue).
      assign hit_stream[s] = match_s[s] | raw_retrain_s;
      assign hit_issue_s[s] = match_s[s] && (st_q[s].conf >= 3'd2);
      // A146 byte-sliced str_ext + 16b carry-select adders for hit_pf_addr / match_exp_s / rt_exp_s (<16 FO4 vs 23.0 FO4!)
      assign str_ext[31:0] = st_q[s].stride;
      for (genvar sb = 4; sb < (AXI_ADDR_WIDTH + 7) / 8; sb++) begin : gen_str_ext_b
        localparam int unsigned SW_B = ((AXI_ADDR_WIDTH - sb*8) < 8) ? (AXI_ADDR_WIDTH - sb*8) : 8;
        logic sg_b;
        assign sg_b = st_q[s].stride[31];
        assign str_ext[sb*8 +: SW_B] = {SW_B{sg_b}};
      end
      if (PF_DIST_POW2) begin : gen_dist_sh
        assign rt_pf_str_s[s] = rt_d_q[s] <<< PF_DIST_SH;
      end else begin : gen_dist_mul
        assign rt_pf_str_s[s] = rt_d_q[s] * $signed(AXI_ADDR_WIDTH'(PF_DISTANCE));
      end

      wire [63:0] tl64  = 64'(tr_line_q);
      wire [63:0] pfs64 = 64'(AXI_ADDR_WIDTH'(st_q[s].pf_stride));
      wire [63:0] ste64 = 64'(AXI_ADDR_WIDTH'(str_ext));
      wire [63:0] rtl64 = 64'(rt_line_q[s]);
      wire [63:0] rtd64 = 64'(AXI_ADDR_WIDTH'(rt_d_q[s]));
      wire [63:0] hpf64, mex64, rex64;
      wire [4:0]  hc_g, mc_g, rc_g;
      assign hc_g[0] = 1'b0; assign mc_g[0] = 1'b0; assign rc_g[0] = 1'b0;
      for (genvar cg = 0; cg < 4; cg++) begin : gen_csa64
        wire [16:0] hs0 = {1'b0, tl64[cg*16 +: 16]}  + {1'b0, pfs64[cg*16 +: 16]};
        wire [16:0] hs1 = {1'b0, tl64[cg*16 +: 16]}  + {1'b0, pfs64[cg*16 +: 16]} + 17'd1;
        wire [16:0] ms0 = {1'b0, tl64[cg*16 +: 16]}  + {1'b0, ste64[cg*16 +: 16]};
        wire [16:0] ms1 = {1'b0, tl64[cg*16 +: 16]}  + {1'b0, ste64[cg*16 +: 16]} + 17'd1;
        wire [16:0] rs0 = {1'b0, rtl64[cg*16 +: 16]} + {1'b0, rtd64[cg*16 +: 16]};
        wire [16:0] rs1 = {1'b0, rtl64[cg*16 +: 16]} + {1'b0, rtd64[cg*16 +: 16]} + 17'd1;
        wire [16:0] hs  = hc_g[cg] ? hs1 : hs0;
        wire [16:0] ms  = mc_g[cg] ? ms1 : ms0;
        wire [16:0] rs  = rc_g[cg] ? rs1 : rs0;
        assign hpf64[cg*16 +: 16] = hs[15:0]; assign hc_g[cg+1] = hs[16];
        assign mex64[cg*16 +: 16] = ms[15:0]; assign mc_g[cg+1] = ms[16];
        assign rex64[cg*16 +: 16] = rs[15:0]; assign rc_g[cg+1] = rs[16];
      end
      assign hit_pf_addr[s] = hpf64[AXI_ADDR_WIDTH-1:0];
      assign match_exp_s[s] = mex64[AXI_ADDR_WIDTH-1:0];
      assign rt_exp_s[s]    = rex64[AXI_ADDR_WIDTH-1:0];
    end
    assign any_hit = |hit_stream;
    // A146 per-byte sign-extension of delta_s into 64-bit rt_d_next (avoids
    // 21.5-FO4 32-load unbuffered sign-bit broadcast into rt_d_q).
    logic signed [AXI_ADDR_WIDTH-1:0] rt_d_next [NR_STREAMS];
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_rt_sext
      assign rt_d_next[s][31:0] = delta_s[s];
      for (genvar bi = 4; bi < (AXI_ADDR_WIDTH + 7) / 8; bi++) begin : gen_sext_b
        localparam int unsigned W = (AXI_ADDR_WIDTH - bi*8 < 8) ? AXI_ADDR_WIDTH - bi*8 : 8;
        logic sb_b;
        assign sb_b = delta_s[s][31];
        assign rt_d_next[s][bi*8 +: W] = {W{sb_b}};
      end
    end
    // A146 byte-sliced rt_d_q & rt_line_q per stream eliminates 128-load broadcast on tr_ar_q & retrain_s[s] (<14 FO4!)
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_rt_pipe_s
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_rtp_ff
        if (!rst_ni) rt_pend_q[s] <= 1'b0;
        else         rt_pend_q[s] <= tr_ar_q & retrain_s[s];
      end
      for (genvar bi = 0; bi < (AXI_ADDR_WIDTH + 7) / 8; bi++) begin : gen_rtd_b
        localparam int unsigned LO = bi * 8;
        localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
        logic en_d, en_l;
        assign en_d = tr_ar_q & retrain_s[s];
        assign en_l = tr_ar_q & retrain_s[s];
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_d_ff
          if (!rst_ni)   rt_d_q[s][HI:LO] <= '0;
          else if (en_d) rt_d_q[s][HI:LO] <= rt_d_next[s][HI:LO];
        end
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_l_ff
          if (!rst_ni)   rt_line_q[s][HI:LO] <= '0;
          else if (en_l) rt_line_q[s][HI:LO] <= tr_line_q[HI:LO];
        end
      end
    end

    // A146 group-buffered match_last_oh across hit_addr bytes!
    logic                      hit_issue;
    logic [AXI_ADDR_WIDTH-1:0] hit_addr;
    logic [NR_STREAMS-1:0] match_last_oh;
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_match_last
      if (s == NR_STREAMS - 1) begin : gen_ml_top
        assign match_last_oh[s] = match_s[s];
      end else begin : gen_ml_n
        assign match_last_oh[s] = match_s[s] & ~(|match_s[NR_STREAMS-1:s+1]);
      end
    end
    assign hit_issue = |(match_last_oh & hit_issue_s);
    for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_hit_addr_g
      logic [NR_STREAMS-1:0] ml_g;
      assign ml_g = match_last_oh;
      for (genvar bl = 0; bl < 8; bl++) begin : gen_bl
        localparam int unsigned b = bg * 8 + bl;
        if (b < AXI_ADDR_WIDTH) begin : gen_in
          wire [NR_STREAMS-1:0] hb;
          for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_s
            assign hb[s] = ml_g[s] & hit_pf_addr[s][b];
          end
          assign hit_addr[b] = |hb;
        end
      end
    end
    assign train   = tr_ar_q && (any_hit || any_free);
    assign issue   = tr_ar_q && (any_hit ? hit_issue : any_free);
    for (genvar bi = 0; bi < (AXI_ADDR_WIDTH + 7) / 8; bi++) begin : gen_pf_addr_mux
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic any_hit_b;
      assign any_hit_b = any_hit;
      assign pf_addr[HI:LO] = any_hit_b ? hit_addr[HI:LO] : alloc_pf_addr[HI:LO];
    end

    // Per-field A146 byte-sliced stream state owners + buffered issue (<15 FO4 vs 22.0 FO4!)
    for (genvar s = 0; s < NR_STREAMS; s++) begin : gen_stream_upd
      wire do_mat_s = tr_ar_q & match_s[s];
      wire do_ret_s = tr_ar_q & retrain_s[s];
      wire do_alc_s = tr_ar_q & ~any_hit & alloc_oh[s];

      assign st_d[s].valid = do_alc_s ? 1'b1 : st_q[s].valid;
      assign st_d[s].conf  = do_mat_s ? ((st_q[s].conf == 3'b111) ? 3'b111 : (st_q[s].conf + 3'd1))
                           : do_ret_s ? 3'd1
                           : do_alc_s ? 3'd0 : st_q[s].conf;

      wire [31:0] line_b32 = LINE_BYTES[31:0];
      for (genvar bi = 0; bi < 4; bi++) begin : gen_str_b
        logic dr_b, da_b;
        assign dr_b = do_ret_s;
        assign da_b = do_alc_s;
        assign st_d[s].stride[bi*8 +: 8] =
            dr_b ? delta_s[s][bi*8 +: 8] : (da_b ? line_b32[bi*8 +: 8] : st_q[s].stride[bi*8 +: 8]);
      end

      wire [AXI_ADDR_WIDTH-1:0] pfs_init = AXI_ADDR_WIDTH'(LINE_BYTES * PF_DISTANCE);
      for (genvar bi = 0; bi < (AXI_ADDR_WIDTH + 7) / 8; bi++) begin : gen_adr_b
        localparam int unsigned LO = bi * 8;
        localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
        logic ua_b, dm_b, da_b, rp_b;
        assign ua_b = do_mat_s | do_ret_s | do_alc_s;
        assign dm_b = do_mat_s;
        assign da_b = do_alc_s;
        assign rp_b = rt_pend_q[s];
        assign st_d[s].addr[HI:LO] = ua_b ? tr_line_q[HI:LO] : st_q[s].addr[HI:LO];
        assign st_d[s].exp_addr[HI:LO] =
            dm_b ? match_exp_s[s][HI:LO] :
            da_b ? alloc_exp_addr[HI:LO] :
            rp_b ? rt_exp_s[s][HI:LO]    : st_q[s].exp_addr[HI:LO];
        assign st_d[s].pf_stride[HI:LO] =
            da_b ? pfs_init[HI:LO] : (rp_b ? rt_pf_str_s[s][HI:LO] : st_q[s].pf_stride[HI:LO]);
      end

      always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_ctl_ff
        if (!rst_ni) begin st_q[s].valid <= 1'b0; st_q[s].conf <= '0; st_q[s].stride <= '0; end
        else         begin st_q[s].valid <= st_d[s].valid; st_q[s].conf <= st_d[s].conf; st_q[s].stride <= st_d[s].stride; end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_adr_ff
        if (!rst_ni) st_q[s].addr <= '0;
        else         st_q[s].addr <= st_d[s].addr;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_exp_ff
        if (!rst_ni) st_q[s].exp_addr <= '0;
        else         st_q[s].exp_addr <= st_d[s].exp_addr;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_pfs_ff
        if (!rst_ni) st_q[s].pf_stride <= '0;
        else         st_q[s].pf_stride <= st_d[s].pf_stride;
      end
    end

    // --- AXI merge: demand always preferred; PF only when AR idle ---
    // Track PF request + outstanding so R beats are absorbed here and never
    // forwarded to L2 (L2 r_ready is 0 outside S_MISS_R/S_BYPASS_R — a PF R
    // left unabsorbed deadlocks axi2mem forever).
    logic pf_pending_q, pf_pending_d;
    logic pf_ot_q, pf_ot_d;  // PF AR accepted, waiting for R last
    logic [AXI_ADDR_WIDTH-1:0] pf_addr_q, pf_addr_d;
    // Upstream reads already owning the reserved id. While any is outstanding a
    // prefetch response would be indistinguishable from the demand burst, so
    // no prefetch may be injected and the absorb path must stay closed.
    localparam logic [AXI_ID_WIDTH-1:0] PF_ID = '1;
    logic [3:0] up_pfid_ot_q, up_pfid_ot_d;
    logic pf_inject, pf_beat, up_pfid_alias;

    assign up_pfid_alias = up_req_i.ar_valid && (up_req_i.ar.id == PF_ID);
    assign pf_inject     = pf_pending_q && !up_req_i.ar_valid && !pf_ot_q &&
                           (up_pfid_ot_q == '0);
    assign pf_beat       = pf_ot_q && dn_resp_i.r_valid &&
                           (dn_resp_i.r.id == PF_ID);

    // Isolate 64-bit pf_addr_d per byte lane off a dedicated low-fanout strobe
    // so pf_pending_d / pf_ot_d / up_pfid_ot_d never pay a 64-bit mux broadcast.
    for (genvar bi = 0; bi < (AXI_ADDR_WIDTH + 7) / 8; bi++) begin : gen_pf_addr_d
      localparam int unsigned LO = bi * 8;
      localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
      logic pf_addr_we_b;
      assign pf_addr_we_b = issue && !pf_ot_q;
      assign pf_addr_d[HI:LO] = pf_addr_we_b ? pf_addr[HI:LO] : pf_addr_q[HI:LO];
    end

    // Split pf_pending_d / pf_ot_d / up_pfid_ot_d + precomputed +1/-1 (eliminates +1 -> -1 cascade!)
    wire pf_inj_fire = pf_inject & dn_resp_i.ar_ready;
    assign pf_pending_d = pf_inj_fire ? 1'b0 : ((issue & ~pf_ot_q) ? 1'b1 : pf_pending_q);
    assign pf_ot_d      = (pf_beat & dn_resp_i.r.last) ? 1'b0 : (pf_inj_fire ? 1'b1 : pf_ot_q);

    wire up_pf_inc = !pf_inject && dn_req_o.ar_valid && dn_resp_i.ar_ready && (dn_req_o.ar.id == PF_ID);
    wire up_pf_dec = up_resp_o.r_valid && up_req_i.r_ready && up_resp_o.r.last && (up_resp_o.r.id == PF_ID);
    wire [3:0] up_ot_p1 = up_pfid_ot_q + 4'd1;
    wire [3:0] up_ot_m1 = up_pfid_ot_q - 4'd1;
    assign up_pfid_ot_d = (up_pf_inc ^ up_pf_dec) ? (up_pf_inc ? up_ot_p1 : up_ot_m1) : up_pfid_ot_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pfp_ff
      if (!rst_ni) pf_pending_q <= 1'b0;
      else         pf_pending_q <= pf_pending_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pfo_ff
      if (!rst_ni) pf_ot_q <= 1'b0;
      else         pf_ot_q <= pf_ot_d;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pfu_ff
      if (!rst_ni) up_pfid_ot_q <= '0;
      else         up_pfid_ot_q <= up_pfid_ot_d;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) pf_addr_q <= '0;
      else         pf_addr_q <= pf_addr_d;
    end

    // Default: pass through demand. Hold demand AR while a PF is outstanding
    // so R demux stays unambiguous (PF uses a reserved id).
    always_comb begin
      dn_req_o  = up_req_i;
      up_resp_o = dn_resp_i;

      // Block only the demand ARs that would alias the reserved id: any other
      // id stays independently routable while a prefetch is outstanding.
      if ((pf_ot_q || pf_inject) && up_pfid_alias) begin
        dn_req_o.ar_valid = 1'b0;
        up_resp_o.ar_ready = 1'b0;
      end

      // Inject PF AR when upper AR idle and no PF OT
      // Demand always wins the AR channel, and only one prefetch may be in
      // flight: the PF response is absorbed here, so a second one would have
      // no reserved id to come back on.
      if (pf_inject) begin
        dn_req_o.ar_valid = 1'b1;
        dn_req_o.ar       = up_req_i.ar;  // inherit size/burst/cache defaults
        dn_req_o.ar.addr  = pf_addr_q;
        dn_req_o.ar.id    = PF_ID;        // reserved PF id (all-ones)
        dn_req_o.ar.len   = '0;           // single-beat probe
      end

      // Absorb PF R: do not present to upper; assert r_ready toward memory
      if (pf_beat) begin
        up_resp_o.r_valid = 1'b0;
        dn_req_o.r_ready  = 1'b1;
      end
    end

    assign pf_issue_o = issue;
    assign pf_train_o = train;

  end

endmodule
