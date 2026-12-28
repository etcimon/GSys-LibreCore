// hyp8 provenance: REWRITTEN for the 8-FO4 frontend (staged redirect record)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_fe_redirect — the frontend's single redirect point.
//
// All redirect sources are arbitrated ONCE, combinationally, with the
// original priority (trap > eret > commit/peer > debug > SMT restore >
// mispredict), then the prediction-path sources at lower priority
// (replay reseed > BTB override > response override). The winning record —
// {pc, step, reseed, trap, src} — is REGISTERED and applied for exactly one
// cycle: g6lc_fe_nextline takes red_pc_i into the npc_d mux and the FTQ
// reseeds from it.
//
// The register is also where the fetch epoch lives: every captured record
// increments epoch_q, so during the apply cycle epoch_o already reads the
// new epoch. Stages and queues stamp their state with epoch_i at accept;
// anything stamped with an older epoch once epoch_o advances is dead
// (FTQ head/peek, realign stage B, the queue's per-lane heads, the RAS
// speculative update, the registered restore).
//
// A registered record is squashable only by a STRONGER arbiter winner in its
// apply cycle (an architectural redirect or a mispredict squashes a pending
// replay/override — the replay is re-presented by its own hold anyway, and
// an override loses only wrong-path work). An architectural record pending
// while another wins still applies that cycle; both land in order.
//
// Timing contract (rank 3, overlap + epoch kill): arch/mispredict redirect
// latency to npc_d is +1 cycle versus the combinational npc_select of the
// reference. npc_d itself is not registered: the fetch loop stays
// npc_q -> line table read-ahead -> npc_d (see g6lc_fe_nextline).

module g6lc_fe_redirect
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type bp_resolve_t = logic
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    // ---- architectural sources (same inputs as the reference encoder)
    input  logic                    flush_i,
    input  logic                    ex_valid_i,
    input  logic                    eret_i,
    input  logic [G6LCCfg.VLEN-1:0] epc_i,
    input  logic [G6LCCfg.VLEN-1:0] trap_vector_base_i,
    input  logic                    set_pc_commit_i,
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] commit_hart_i,
    input  logic [G6LCCfg.VLEN-1:0] pc_commit_i,
    input  logic                    halt_i,
    input  logic                    mem_replay_pc_i,
    // C5 storamic resync: forces arch_step on SRC_COMMIT even under halt_i.
    input  logic                    commit_step_i,
    input  logic                    set_debug_pc_i,
    input  logic                    smt_restore_i,
    input  logic [G6LCCfg.VLEN-1:0] smt_npc_restore_i,
    input  logic                    peer_restart_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] peer_restart_pc_i,
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] smt_hart_i,
    // ---- resolve-side mispredict
    input  bp_resolve_t             resolved_branch_i,
    // ---- replay reseed (registered in the frontend, lowest hard priority)
    input  logic                    replay_i,
    input  logic [G6LCCfg.VLEN-1:0] replay_addr_i,
    // ---- prediction overrides (registered upstream)
    input  logic                    ov1_valid_i,    // g6lc_fe_btb_check
    input  logic [G6LCCfg.VLEN-1:0] ov1_pc_i,
    input  logic                    ov2_valid_i,    // g6lc_fe_override
    input  logic [G6LCCfg.VLEN-1:0] ov2_pc_i,

    // ---- registered redirect record, applied for one cycle
    output logic                    red_valid_o,
    output logic [G6LCCfg.VLEN-1:0] red_pc_o,
    output logic                    red_step_o,    // npc steps past pc (FTQ pushed it)
    output logic                    red_reseed_o,  // FTQ flush+push this cycle
    output logic                    red_trap_o,    // trap-class redirect (switch hold)
    output logic [3:0]              red_src_o,     // g6lc_fetch_pkg SRC_* or local
    // hyp8 H27: perf pulses — the override verdict won arbitration and its
    // redirect record is applying this cycle.
    output logic                    ov1_taken_o,
    output logic                    ov2_taken_o,
    // ---- same-cycle arbiter outcomes for the kill/replay plumbing
    // (these events must still take effect the cycle they arrive: kill_s1,
    //  checkpoint suppression, replay clear — they are not delayed by the
    //  record register)
    output logic                    misp_now_o,    // qualified mispredict this cycle
    output logic                    arch_now_o,    // any arch/misp winner this cycle
    output logic                    resolve_active_o, // active-hart resolve this cycle
    // ---- fetch epoch (advances on every captured record)
    output logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] epoch_o
);

  localparam g6lc_fetch_pkg::fetch_geo_t Geo = g6lc_fetch_pkg::geo(G6LCCfg);
  localparam bit FtqEn  = Geo.ftq;
  localparam bit SmtEn  = Geo.smt;
  localparam int unsigned EW = (HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1;

  // local redirect classes appended below the shared SRC_* encoder range
  localparam logic [3:0] SRC_REPLAY = 4'd8;
  localparam logic [3:0] SRC_OV1    = 4'd9;
  localparam logic [3:0] SRC_OV2    = 4'd10;

  // ------------------------------------------------------------------
  // Same-cycle arbitration (verbatim priority of the reference encoder)
  // ------------------------------------------------------------------
  logic resolution_for_active, misp_outranked, is_mispredict;

  // Inline hart qualification + pre-added commit_pc + 4 + A146 byte-sliced arb_pc (<15 FO4 vs 25.5 FO4!)
  wire res_h_ok    = !(SmtEn && !G6LCCfg.SmtDrainedHandoff) || (8'(resolved_branch_i.hart_id) == 8'(smt_hart_i));
  wire cmt_h_ok    = !SmtEn || (8'(commit_hart_i) == 8'(smt_hart_i));
  wire res_act_w   = resolved_branch_i.valid & res_h_ok;
  wire set_pc_h    = set_pc_commit_i & cmt_h_ok;
  wire ex_h        = ex_valid_i & cmt_h_ok;
  wire eret_h      = eret_i & cmt_h_ok;
  wire misp_out_w  = ex_valid_i | eret_i | set_pc_h;
  wire is_misp_w   = res_act_w & resolved_branch_i.is_mispredict & ~misp_out_w;
  assign resolution_for_active = res_act_w;
  assign misp_outranked        = misp_out_w;
  assign is_mispredict         = is_misp_w;

  logic [G6LCCfg.VLEN-1:0] commit_next_pc, debug_halt_pc;
  wire  [G6LCCfg.VLEN-1:0] pc_cmt_p4 = pc_commit_i + {{G6LCCfg.VLEN - 3{1'b0}}, 3'b100};
  for (genvar bi = 0; bi < (G6LCCfg.VLEN / 8); bi++) begin : gen_cnpc_b
    logic hold_b;
    assign hold_b = halt_i | mem_replay_pc_i;
    assign commit_next_pc[bi*8 +: 8] = hold_b ? pc_commit_i[bi*8 +: 8] : pc_cmt_p4[bi*8 +: 8];
  end
  assign debug_halt_pc = G6LCCfg.DmBaseAddress[G6LCCfg.VLEN-1:0]
                         + G6LCCfg.HaltAddress[G6LCCfg.VLEN-1:0];

  wire dbg_req_w = G6LCCfg.DebugEn && set_debug_pc_i;
  logic [3:0] arch_src;
  wire [3:0] arch_src_w =
      (SmtEn && smt_restore_i) ? g6lc_fetch_pkg::SRC_RESTORE :
      dbg_req_w                ? g6lc_fetch_pkg::SRC_DEBUG   :
      ex_h                     ? g6lc_fetch_pkg::SRC_EX      :
      eret_h                   ? g6lc_fetch_pkg::SRC_ERET    :
      set_pc_h                 ? g6lc_fetch_pkg::SRC_COMMIT  :
      peer_restart_valid_i     ? g6lc_fetch_pkg::SRC_PEER    :
      is_misp_w                ? g6lc_fetch_pkg::SRC_MISP    :
                                 g6lc_fetch_pkg::SRC_NONE;
  assign arch_src = arch_src_w;

  logic                    arb_valid;
  logic [G6LCCfg.VLEN-1:0] arb_pc;
  logic                    arb_step;
  logic                    arb_reseed;
  logic                    arb_trap;
  logic [3:0]              arb_src;

  wire has_arch_w  = (SmtEn && smt_restore_i) | dbg_req_w | ex_h | eret_h |
                     set_pc_h | peer_restart_valid_i | is_misp_w;
  wire arb_no_arch_w = ~has_arch_w;
  logic arb_no_arch;
  assign arb_no_arch = arb_no_arch_w;

  logic [3:0] low_src;
  assign low_src   = replay_i ? SRC_REPLAY : (ov1_valid_i ? SRC_OV1 : (ov2_valid_i ? SRC_OV2 : arch_src_w));
  assign arb_valid = has_arch_w || replay_i || ov1_valid_i || ov2_valid_i;
  assign arb_src   = arb_no_arch_w ? low_src : arch_src_w;

  // One-hot 10-source per-byte OR gather for arb_pc eliminates 64-load broadcast!
  wire s_rest = SmtEn && smt_restore_i;
  wire s_dbg  = ~s_rest & dbg_req_w;
  wire s_ex   = ~s_rest & ~dbg_req_w & ex_h;
  wire s_eret = ~s_rest & ~dbg_req_w & ~ex_h & eret_h;
  wire s_cmt  = ~s_rest & ~dbg_req_w & ~ex_h & ~eret_h & set_pc_h;
  wire s_peer = ~s_rest & ~dbg_req_w & ~ex_h & ~eret_h & ~set_pc_h & peer_restart_valid_i;
  wire s_misp = ~s_rest & ~dbg_req_w & ~ex_h & ~eret_h & ~set_pc_h & ~peer_restart_valid_i & is_misp_w;
  wire s_rep  = arb_no_arch_w & replay_i;
  wire s_ov1  = arb_no_arch_w & ~replay_i & ov1_valid_i;
  wire s_ov2  = arb_no_arch_w & ~replay_i & ~ov1_valid_i & ov2_valid_i;

  for (genvar bi = 0; bi < (G6LCCfg.VLEN / 8); bi++) begin : gen_arb_pc_b
    logic r0, r1, r2, r3, r4, r5, r6, r7, r8, r9;
    assign r0 = s_rest; assign r1 = s_dbg;  assign r2 = s_ex;   assign r3 = s_eret; assign r4 = s_cmt;
    assign r5 = s_peer; assign r6 = s_misp; assign r7 = s_rep;  assign r8 = s_ov1;  assign r9 = s_ov2;
    assign arb_pc[bi*8 +: 8] =
        (({8{r0}} & smt_npc_restore_i[bi*8 +: 8])               | ({8{r1}} & debug_halt_pc[bi*8 +: 8])) |
        (({8{r2}} & trap_vector_base_i[bi*8 +: 8])              | ({8{r3}} & epc_i[bi*8 +: 8]))         |
        (({8{r4}} & commit_next_pc[bi*8 +: 8])                  | ({8{r5}} & peer_restart_pc_i[bi*8 +: 8])) |
        (({8{r6}} & resolved_branch_i.target_address[bi*8 +: 8])| ({8{r7}} & replay_addr_i[bi*8 +: 8])) |
        (({8{r8}} & ov1_pc_i[bi*8 +: 8])                        | ({8{r9}} & ov2_pc_i[bi*8 +: 8]));
  end

  always_comb begin : arb_select_ctl
    arb_step   = FtqEn;
    arb_reseed = 1'b1;
    arb_trap   = 1'b0;
    unique case (arch_src)
      g6lc_fetch_pkg::SRC_EX: begin
        arb_trap = 1'b1;
      end
      g6lc_fetch_pkg::SRC_ERET: begin
        arb_trap = 1'b1;
      end
      g6lc_fetch_pkg::SRC_COMMIT: begin
        arb_step   = FtqEn & (~halt_i | commit_step_i);
        arb_reseed = flush_i;
      end
      g6lc_fetch_pkg::SRC_PEER,
      g6lc_fetch_pkg::SRC_MISP: ;
      g6lc_fetch_pkg::SRC_DEBUG: begin
        arb_trap = 1'b1;
      end
      g6lc_fetch_pkg::SRC_RESTORE: begin
        // With an FTQ the reseeded entry owns the restore window, so the
        // NPC enqueue cursor must step past it like any other reseed.
        arb_step = FtqEn;
      end
      default: begin
        arb_step   = 1'b0;
        arb_reseed = 1'b0;
      end
    endcase
    if (arb_no_arch) begin
      if (replay_i || ov1_valid_i || ov2_valid_i) begin
        arb_step   = FtqEn;
        arb_reseed = 1'b1;
      end
    end
  end

  assign misp_now_o = is_mispredict;
  assign resolve_active_o = resolution_for_active;
  assign arch_now_o = arb_valid && (arb_src != SRC_REPLAY) &&
                      (arb_src != SRC_OV1) && (arb_src != SRC_OV2);

  // ------------------------------------------------------------------
  // Registered record + epoch
  // ------------------------------------------------------------------
  logic                    red_valid_q;
  logic [G6LCCfg.VLEN-1:0] red_pc_q;
  logic                    red_step_q;
  logic                    red_reseed_q;
  logic                    red_trap_q;
  logic [3:0]              red_src_q;
  logic [EW-1:0]           epoch_q;

  // A pending weak record (replay/override) is squashed by a stronger winner;
  // a pending hard record still applies — the new winner queues behind it.
  logic pending_weak, squash;
  assign pending_weak = red_valid_q &&
      ((red_src_q == SRC_REPLAY) || (red_src_q == SRC_OV1) || (red_src_q == SRC_OV2));
  assign squash = pending_weak && arch_now_o;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      red_valid_q  <= 1'b0;
      red_pc_q     <= '0;
      red_step_q   <= 1'b0;
      red_reseed_q <= 1'b0;
      red_trap_q   <= 1'b0;
      red_src_q    <= g6lc_fetch_pkg::SRC_NONE;
      epoch_q      <= '0;
    end else begin
      if (arb_valid) begin
        red_valid_q  <= 1'b1;
        red_pc_q     <= arb_pc;
        red_step_q   <= arb_step;
        red_reseed_q <= arb_reseed;
        red_trap_q   <= arb_trap;
        red_src_q    <= arb_src;
        // the record creates the next epoch; during its apply cycle the
        // pipeline already sees it
        epoch_q      <= epoch_q + EW'(1);
      end else begin
        red_valid_q <= 1'b0;
      end
    end
  end

  assign red_valid_o  = red_valid_q && !squash;
  assign red_pc_o     = red_pc_q;
  assign red_step_o   = red_step_q;
  assign red_reseed_o = red_reseed_q;
  assign red_trap_o   = red_trap_q;
  assign red_src_o    = red_src_q;
  assign ov1_taken_o  = red_valid_o && (red_src_q == SRC_OV1);
  assign ov2_taken_o  = red_valid_o && (red_src_q == SRC_OV2);
  assign epoch_o      = epoch_q;

endmodule
