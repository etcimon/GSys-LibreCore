// hyp8 provenance: REWRITTEN for the 8-FO4 frontend (response-side verdict)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// g6lc_fe_override — override #2 and the verdict stage of the response path.
//
// Stage L (lookup, registered): captures the realigned slot bundle, the
// response-keyed predictor lookups (BHT/TAGE chain + BTB/ITTAGE + RAS top)
// and the window metadata (vaddr, epoch, prefix-filter base, carry flags).
// The predecode bundle is NOT re-registered: it arrives already registered
// from instr_scan (which captured instr_o at the same edge stage L samples
// the slot bundle), so the rvi_*/rvc_* inputs are consumed combinationally
// at stage S.
//
// Stage S (select, same-cycle comb -> registered verdict + instruction-queue
// present): the reference cf_select priority — the lowest slot's prediction
// wins, with the leftover-complete slot0 override — followed by the
// fetchability/consumption gates. Its products drive the instruction queue
// THIS cycle (valid/cf_type/predict_address/ckpt) so consumed_o, the RAS
// push/pop and the checkpoint allocation close in one cycle exactly as the
// reference did.
//
// The verdict compares the selected target with the stream's recorded guess
// for the block after this window (the line/redirect guess captured at
// request-accept time, carried in the window metadata): agreement = no
// redirect; disagreement = override #2, a registered record that bumps the
// fetch epoch and restarts the stream at predict_address. The same live
// verdict trains the next-line table for this window's block (taken ->
// target, not-taken -> clear).
//
// Cut: rank 3 (overlap + epoch kill) for the override; rank 4 (front-end
// depth) for the two response stages added here. Latency: +2 cycles between
// the scan stage and the queue.

module g6lc_fe_override
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::Hyp8,
    parameter type bht_prediction_t = logic,
    parameter type btb_prediction_t = logic,
    parameter type ras_t = logic
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    flush_i,
    input  logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] epoch_i,
    input  logic                    fetch_translation_en_i,

    // ---- stage-L inputs (from instr_realign stage B + instr_scan + bp lookups)
    // window meta (stamped at response accept, carried in the meta pipeline)
    input  logic                    win_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] win_vaddr_i,
    input  logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] win_epoch_i,
    // the stream's recorded guess for the block after this window
    input  logic                    win_line_taken_i,
    input  logic [G6LCCfg.VLEN-1:0] win_line_target_i,
    // leftover state of this window
    input  logic                    serving_unaligned_i,
    input  logic                    carry_done_i,
    input  logic [63:0]             present_exp_i,
    // slot bundle (instr_realign stage B)
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              vld_raw_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][31:0]        instr_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] addr_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] base_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] off_i,
    // predecode (instr_scan registered outputs)
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvi_return_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvi_call_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvi_branch_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvi_jalr_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvi_jump_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] rvi_imm_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_branch_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_jump_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_jr_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_return_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_jalr_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              rvc_call_i,
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0] rvc_imm_i,
    // predictor verdicts for this window — hyp8: REGISTERED by the fabric
    // (P2 verdict stage), live during the stage-S cycle; they bypass stage L
    // and are consumed directly by the select below. ras_predict_i is the
    // live stack top, captured into l_ras_q at the stage-L edge.
    input  bht_prediction_t [G6LCCfg.INSTR_PER_FETCH-1:0]   bht_pred_i,
    input  btb_prediction_t [G6LCCfg.INSTR_PER_FETCH-1:0]   btb_pred_i,
    input  ras_t                                          ras_predict_i,
    // ---- stage-S same-cycle handshake (instruction queue consumption)
    input  logic [G6LCCfg.INSTR_PER_FETCH-1:0]              consumed_i,
    input  logic [G6LCCfg.VLEN-1:0]                         resume_pc_i,

    // ---- stage-L registered outputs are internal; stage-S outputs to the queue
    output logic                    s_valid_o,     // a live window is at stage S
    output logic                    s_win_o,       // a window occupies stage S (live or dead)
    output logic [G6LCCfg.VLEN-1:0] s_vaddr_o,
    // the window's realigned payload, re-exported for the queue write
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0][31:0]               s_instr_o,
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0][G6LCCfg.VLEN-1:0]   s_addr_o,
    // instruction-queue presentation (stage-S comb)
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0] iq_valid_o,
    output cf_t [G6LCCfg.INSTR_PER_FETCH-1:0]  iq_cf_type_o,
    output logic [G6LCCfg.VLEN-1:0]            iq_predict_address_o,
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0] iq_is_call_o,
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0] iq_is_return_o,
    output logic [G6LCCfg.INSTR_PER_FETCH-1:0] bp_push_cf_o,
    // RAS speculative update (epoch-qualified by the window's own epoch)
    output logic                    ras_push_o,
    output logic                    ras_pop_o,
    output logic [G6LCCfg.VLEN-1:0] ras_update_o,
    output logic [((HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1)-1:0] spec_epoch_o,
    // window bookkeeping exported to the frontend
    output logic                    s_carry_done_o,
    output logic                    s_serving_unaligned_o,
    output logic                    s_protect_o,   // split-branch protected carry
    output logic                    s_bp_valid_o,  // a CF was predicted this window
    output logic [G6LCCfg.VLEN-1:0] s_predict_o,   // selected target (comb)
    output logic                    spec_mark_o,   // window holds branch/ret/jalr
    output logic [G6LCCfg.VLEN-1:0] s_cf_pc_o,     // pc of the cf_select winner (loop-buffer end)
    // ---- registered verdict (applies next cycle via g6lc_fe_redirect)
    output logic                    ov2_valid_o,
    output logic [G6LCCfg.VLEN-1:0] ov2_pc_o,
    // ---- line-table training (registered with the verdict)
    output logic                    train_valid_o,
    output logic [G6LCCfg.VLEN-1:0] train_pc_o,
    output logic                    train_taken_o,
    output logic [G6LCCfg.VLEN-1:0] train_target_o,
    // the predicting slot's CF class is inside the tagged check's
    // adjudication domain (Return -> RAS; JumpR -> tagged BTB only where
    // g6lc_fe_btb_check's i_chk_btb is live). Only such verdicts may leave
    // a taken guess in the untagged line table: a guess the check cannot
    // back re-fires override #1 on every revisit.
    output logic                    train_tagdom_o,
    output logic                    train_uncond_o
);

  localparam int unsigned NrInstr = G6LCCfg.INSTR_PER_FETCH;
  localparam int unsigned IdxW = (NrInstr > 1) ? $clog2(NrInstr) : 1;
  localparam int unsigned BLOCK_W = G6LCCfg.FETCH_ALIGN_BITS;
  localparam int unsigned EW = (HypCfg.FeEpochBits > 0) ? HypCfg.FeEpochBits : 1;
  // Mirrors gen_no_chk_btb in g6lc_fe_btb_check: the tagged check can only
  // back a JumpR guess where its tagged BTB instance is live. Under
  // TAGE_LITE + BPIndirectEn that instance is compiled out, leaving the RAS
  // as the only adjudicator — Return guesses alone are tag-domain.
  localparam bit CHK_TAGGED_BTB =
      (G6LCCfg.BTBEntries != 0) && HypCfg.FeOverridePred
      && !(G6LCCfg.BPType == config_pkg::TAGE_LITE && G6LCCfg.BPIndirectEn);

  // ------------------------------------------------------------------
  // Stage L — lookup register
  // ------------------------------------------------------------------
  logic                    l_valid_q;
  logic [G6LCCfg.VLEN-1:0] l_vaddr_q;
  logic [EW-1:0]           l_epoch_q;
  logic                    l_line_taken_q;
  logic [G6LCCfg.VLEN-1:0] l_line_target_q;
  logic                    l_unaligned_q;
  logic                    l_carry_done_q;
  logic [63:0]             l_present_exp_q;
  logic [NrInstr-1:0]      l_vld_q;
  logic [NrInstr-1:0][31:0] l_instr_q;
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] l_addr_q, l_base_q, l_off_q;
  ras_t                        l_ras_q;
  // prediction saved for the carried lower half: the uppermost position's
  // prediction of the PREVIOUS window (bht_q/btb_q of the reference)
  bht_prediction_t prev_bht_q;
  btb_prediction_t prev_btb_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      l_valid_q       <= 1'b0;
      l_vaddr_q       <= '0;
      l_epoch_q       <= '0;
      l_line_taken_q  <= 1'b0;
      l_line_target_q <= '0;
      l_unaligned_q   <= 1'b0;
      l_carry_done_q  <= 1'b0;
      l_present_exp_q <= '0;
      l_vld_q         <= '0;
      l_instr_q       <= '0;
      l_addr_q        <= '0;
      l_base_q        <= '0;
      l_off_q         <= '0;
      l_ras_q         <= '0;
      prev_bht_q      <= '0;
      prev_btb_q      <= '0;
    end else begin
      l_valid_q       <= win_valid_i & ~flush_i;
      l_vaddr_q       <= win_vaddr_i;
      l_epoch_q       <= win_epoch_i;
      l_line_taken_q  <= win_line_taken_i;
      l_line_target_q <= win_line_target_i;
      l_unaligned_q   <= serving_unaligned_i;
      l_carry_done_q  <= carry_done_i;
      l_present_exp_q <= present_exp_i;
      l_vld_q         <= vld_raw_i;
      l_instr_q       <= instr_i;
      l_addr_q        <= addr_i;
      l_base_q        <= base_i;
      l_off_q         <= off_i;
      l_ras_q         <= ras_predict_i;
      // save this window's uppermost-position prediction for a successor
      // whose slot0 completes a split instruction (reference bht_q/btb_q).
      // hyp8: the verdicts are registered by the fabric and live during the
      // stage-S cycle, so the save edge is the stage-S edge.
      if (l_valid_q) begin
        prev_bht_q <= bht_pred_i[NrInstr-1];
        prev_btb_q <= btb_pred_i[NrInstr-1];
      end
    end
  end

  // ------------------------------------------------------------------
  // Stage S — prefix filter, classify, cf_select, verdict
  // svt-stage: begin S
  // ------------------------------------------------------------------
  // Suppress Stage S in the cycle immediately after Stage S registered an ov2
  // redirect: 1-cycle fetch sources (READ_LB / preloaded loop buffer) can
  // place a sequential fall-through window into Stage L before g6lc_fe_redirect
  // applies ov2 and increments epoch_i on the following edge.
  logic s_live;
  assign s_live = l_valid_q && (l_epoch_q == epoch_i) && !ov2_valid_o;

  // Per-slot shifted prediction (serving_unaligned slot0 uses the saved
  // uppermost prediction of the previous window)
  bht_prediction_t [NrInstr-1:0] bht_shifted;
  btb_prediction_t [NrInstr-1:0] btb_shifted;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_pred_shift
    logic [IdxW-1:0] sel;
    assign sel = l_addr_q[i][IdxW:1] & IdxW'(NrInstr - 1);
    if (i == 0) begin : gen_head
      assign bht_shifted[0] = l_unaligned_q ? prev_bht_q : bht_pred_i[sel];
      assign btb_shifted[0] = l_unaligned_q ? prev_btb_q : btb_pred_i[sel];
    end else begin : gen_tail
      assign bht_shifted[i] = bht_pred_i[sel];
      assign btb_shifted[i] = btb_pred_i[sel];
    end
  end

  // L2 live[]: drop slots with pc < present_exp. Same-window sequential HIT
  // of a forward jump target must not re-issue the +offset/ret prefix; direct
  // jal/call are kept (slot_keep_link). Carried verbatim from the reference.
  // Parallel per-slot prefix filter with split 32-bit hi/lo >= compare
  // (replaces procedural NrInstr loop calling nested 3-deep package functions).
  // Wire-flattened prefix filter + 3:2 Carry-Save Adders on direct targets (<18 FO4!)
  logic [NrInstr-1:0] instruction_valid;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_slot_live
    wire [63:0] addr64 = 64'(l_addr_q[i]);
    wire hi_gt = (addr64[63:32] >  l_present_exp_q[63:32]);
    wire hi_eq = (addr64[63:32] == l_present_exp_q[63:32]);
    wire lo_ge = (addr64[31:0]  >= l_present_exp_q[31:0]);
`ifdef G6LC_NO_PREFIX_FILTER
    wire ge_exp = 1'b1;
`else
    wire ge_exp = ((i == 0) && l_unaligned_q) || hi_gt || (hi_eq && lo_ge);
`endif
    wire keep_link = ge_exp || rvi_jump_i[i] || rvc_jump_i[i] || rvi_call_i[i] || rvc_call_i[i];
    assign instruction_valid[i] = l_vld_q[i] && keep_link;
  end

  // 3:2 Carry-Save Adders (csa_s + (csa_c << 1)) replace two serial 64b CPAs!
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] direct_rvi_target, direct_rvc_target;
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] ras_upd2_c, ras_upd4_c;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_direct_target
    wire [G6LCCfg.VLEN-1:0] a_b = l_base_q[i];
    wire [G6LCCfg.VLEN-1:0] b_o = l_off_q[i];
    wire [G6LCCfg.VLEN-1:0] c_i = rvi_imm_i[i];
    wire [G6LCCfg.VLEN-1:0] c_c = rvc_imm_i[i];
    wire [G6LCCfg.VLEN-1:0] s_rvi = a_b ^ b_o ^ c_i;
    wire [G6LCCfg.VLEN-1:0] k_rvi = (a_b & b_o) | (a_b & c_i) | (b_o & c_i);
    wire [G6LCCfg.VLEN-1:0] s_rvc = a_b ^ b_o ^ c_c;
    wire [G6LCCfg.VLEN-1:0] k_rvc = (a_b & b_o) | (a_b & c_c) | (b_o & c_c);
    assign direct_rvi_target[i] = s_rvi + {k_rvi[G6LCCfg.VLEN-2:0], 1'b0};
    assign direct_rvc_target[i] = s_rvc + {k_rvc[G6LCCfg.VLEN-2:0], 1'b0};

    wire [G6LCCfg.VLEN-1:0] c2 = G6LCCfg.VLEN'(2);
    wire [G6LCCfg.VLEN-1:0] c4 = G6LCCfg.VLEN'(4);
    wire [G6LCCfg.VLEN-1:0] s_u2 = a_b ^ b_o ^ c2;
    wire [G6LCCfg.VLEN-1:0] k_u2 = (a_b & b_o) | (a_b & c2) | (b_o & c2);
    wire [G6LCCfg.VLEN-1:0] s_u4 = a_b ^ b_o ^ c4;
    wire [G6LCCfg.VLEN-1:0] k_u4 = (a_b & b_o) | (a_b & c4) | (b_o & c4);
    assign ras_upd2_c[i] = s_u2 + {k_u2[G6LCCfg.VLEN-2:0], 1'b0};
    assign ras_upd4_c[i] = s_u4 + {k_u4[G6LCCfg.VLEN-2:0], 1'b0};
  end

  logic [NrInstr-1:0] raw_cls_br, raw_cls_call, raw_cls_jump, raw_cls_ret, raw_cls_jalr;
  logic [NrInstr-1:0] is_branch, is_call, is_jump, is_return, is_jalr;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_cf_class
    assign raw_cls_br[i]   = rvi_branch_i[i] | rvc_branch_i[i];
    assign raw_cls_call[i] = rvi_call_i[i]   | rvc_call_i[i];
    assign raw_cls_ret[i]  = rvi_return_i[i] | rvc_return_i[i];
    assign raw_cls_jump[i] = rvi_jump_i[i]   | rvc_jump_i[i];
    assign raw_cls_jalr[i] = ~raw_cls_ret[i] & (rvi_jalr_i[i] | rvc_jalr_i[i] | rvc_jr_i[i]);
    assign is_branch[i] = instruction_valid[i] & raw_cls_br[i];
    assign is_call[i]   = instruction_valid[i] & raw_cls_call[i];
    assign is_return[i] = instruction_valid[i] & raw_cls_ret[i];
    assign is_jump[i]   = instruction_valid[i] & raw_cls_jump[i];
    assign is_jalr[i]   = instruction_valid[i] & raw_cls_jalr[i];
  end

  // taken/not-taken and target select. Each slot computes its own
  // target. The lowest slot that writes a prediction wins, which is the
  // same result as the old high-to-low overwrite, without a serial chain
  // of target muxes. The three-operand address adds stay per slot.
  // Candidate target and fetchability per slot evaluated with flat one-hot
  // selection and per-arm parallel fetchability (removes the 4-level priority
  // ternary mux and post-mux predict_fetchable from the Stage-S cone).
  // Elaboration-specialized execute-region helper (H-RL5 + H-PT3 — zero runtime 65b adder!)
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] slot_pred_cand;
  logic [NrInstr-1:0]                   slot_fetch;
  logic                                 fetch_ras;

  if (G6LCCfg.NrExecuteRegionRules == 0) begin : gen_ras_exec_all
    assign fetch_ras = 1'b1;
  end else begin : gen_ras_exec_rules
    wire [63:0] ras_pa64 = 64'(l_ras_q.ra);
    wire [config_pkg::NrMaxRules-1:0] r_hit;
    for (genvar rk = 0; rk < config_pkg::NrMaxRules; rk++) begin : gen_rk
      if (rk < G6LCCfg.NrExecuteRegionRules) begin : gen_act
        localparam logic [63:0] RB = G6LCCfg.ExecuteRegionAddrBase[rk];
        localparam logic [63:0] RL = G6LCCfg.ExecuteRegionLength[rk];
        localparam logic [64:0] RE = 65'(RB) + 65'(RL);
        localparam bit RP = (RL != 64'd0) && ((RL & (RL - 64'd1)) == 64'd0) && ((RB & (RL - 64'd1)) == 64'd0);
        if (RP) begin : gen_pot
          localparam logic [63:0] RM = ~(RL - 64'd1);
          wire [63:0] mpa = ras_pa64 & RM;
          assign r_hit[rk] = ((mpa[15:0] == RB[15:0]) & (mpa[31:16] == RB[31:16])) &
                             ((mpa[47:32] == RB[47:32]) & (mpa[63:48] == RB[63:48]));
        end else begin : gen_cmp
          assign r_hit[rk] = (ras_pa64 >= RB) && ({1'b0, ras_pa64} < RE);
        end
      end else begin : gen_off
        assign r_hit[rk] = 1'b0;
      end
    end
    assign fetch_ras = fetch_translation_en_i | (|r_hit);
  end

  for (genvar i = 0; i < NrInstr; i++) begin : gen_slot_cand
    wire raw_lo_j    = (i == 0) && l_unaligned_q && rvi_jump_i[0];
    wire raw_ret     = rvi_return_i[i] | rvc_return_i[i];
    wire raw_jalr    = (G6LCCfg.BTBEntries != 0) && ~raw_ret
                       && (rvi_jalr_i[i] | rvc_jalr_i[i] | rvc_jr_i[i]);
    wire raw_rvc_dir = rvc_branch_i[i] | rvc_jump_i[i];

    wire sel_lo_j = raw_lo_j;
    wire sel_ret  = ~sel_lo_j & raw_ret;
    wire sel_jalr = ~sel_lo_j & raw_jalr;
    wire sel_rvc  = ~sel_lo_j & ~raw_ret & ~raw_jalr & raw_rvc_dir;
    wire sel_rvi  = ~sel_lo_j & ~raw_ret & ~raw_jalr & ~raw_rvc_dir;

    for (genvar sb = 0; sb < G6LCCfg.VLEN / 8; sb++) begin : gen_cand_b
      wire srvi_b  = sel_lo_j | sel_rvi;
      wire srvc_b  = sel_rvc;
      wire sret_b  = sel_ret;
      wire sjalr_b = sel_jalr;
      assign slot_pred_cand[i][8*sb +: 8] =
          (({8{srvi_b}}  & direct_rvi_target[i][8*sb +: 8]) |
           ({8{srvc_b}}  & direct_rvc_target[i][8*sb +: 8])) |
          (({8{sret_b}}  & l_ras_q.ra[8*sb +: 8])           |
           ({8{sjalr_b}} & btb_shifted[i].target_address[8*sb +: 8]));
    end

    wire fetch_rvi, fetch_rvc, fetch_btb;
    if (G6LCCfg.NrExecuteRegionRules == 0) begin : gen_s_exec_all
      assign fetch_rvi = 1'b1;
      assign fetch_rvc = 1'b1;
      assign fetch_btb = 1'b1;
    end else begin : gen_s_exec_rules
      wire [63:0] pa_rvi = 64'(direct_rvi_target[i]);
      wire [63:0] pa_rvc = 64'(direct_rvc_target[i]);
      wire [63:0] pa_btb = 64'(btb_shifted[i].target_address);
      wire [config_pkg::NrMaxRules-1:0] h_rvi, h_rvc, h_btb;
      for (genvar rk = 0; rk < config_pkg::NrMaxRules; rk++) begin : gen_rk
        if (rk < G6LCCfg.NrExecuteRegionRules) begin : gen_act
          localparam logic [63:0] RB = G6LCCfg.ExecuteRegionAddrBase[rk];
          localparam logic [63:0] RL = G6LCCfg.ExecuteRegionLength[rk];
          localparam logic [64:0] RE = 65'(RB) + 65'(RL);
          localparam bit RP = (RL != 64'd0) && ((RL & (RL - 64'd1)) == 64'd0) && ((RB & (RL - 64'd1)) == 64'd0);
          if (RP) begin : gen_pot
            localparam logic [63:0] RM = ~(RL - 64'd1);
            wire [63:0] mr = pa_rvi & RM;
            wire [63:0] mc = pa_rvc & RM;
            wire [63:0] mb = pa_btb & RM;
            assign h_rvi[rk] = ((mr[15:0] == RB[15:0]) & (mr[31:16] == RB[31:16])) &
                               ((mr[47:32] == RB[47:32]) & (mr[63:48] == RB[63:48]));
            assign h_rvc[rk] = ((mc[15:0] == RB[15:0]) & (mc[31:16] == RB[31:16])) &
                               ((mc[47:32] == RB[47:32]) & (mc[63:48] == RB[63:48]));
            assign h_btb[rk] = ((mb[15:0] == RB[15:0]) & (mb[31:16] == RB[31:16])) &
                               ((mb[47:32] == RB[47:32]) & (mb[63:48] == RB[63:48]));
          end else begin : gen_cmp
            assign h_rvi[rk] = (pa_rvi >= RB) && ({1'b0, pa_rvi} < RE);
            assign h_rvc[rk] = (pa_rvc >= RB) && ({1'b0, pa_rvc} < RE);
            assign h_btb[rk] = (pa_btb >= RB) && ({1'b0, pa_btb} < RE);
          end
        end else begin : gen_off
          assign h_rvi[rk] = 1'b0;
          assign h_rvc[rk] = 1'b0;
          assign h_btb[rk] = 1'b0;
        end
      end
      assign fetch_rvi = fetch_translation_en_i | (|h_rvi);
      assign fetch_rvc = fetch_translation_en_i | (|h_rvc);
      assign fetch_btb = fetch_translation_en_i | (|h_btb);
    end

    assign slot_fetch[i] =
        ((sel_lo_j | sel_rvi) & fetch_rvi) |
        (sel_rvc              & fetch_rvc) |
        (sel_ret              & fetch_ras) |
        (sel_jalr             & fetch_btb);
  end

  cf_t [NrInstr-1:0] cf_type;
  logic [NrInstr-1:0] taken_rvi_cf, taken_rvc_cf;
  logic [NrInstr-1:0] slot_pred_v, slot_cf_v, slot_call_v;
  logic [NrInstr-1:0] slot_ras_pop;
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] slot_ras_upd;
  logic [G6LCCfg.VLEN-1:0] predict_address;
  logic                    pred_tagdom;
  logic [G6LCCfg.VLEN-1:0] sel_cf_pc;
  logic ras_push_d, ras_pop_d;
  logic [G6LCCfg.VLEN-1:0] ras_update_d;

  // Evaluate per-slot CF decision off raw_cls_* in parallel with instruction_valid[i]
  // using exclusive unique-case, then gate once with instruction_valid[i] (A118 late-gate).
  for (genvar i = 0; i < NrInstr; i++) begin : gen_cf_slot
    cf_t  raw_cf;
    logic raw_trvi, raw_trvc, raw_pv, raw_rpop;
    always_comb begin
      raw_cf   = NoCF;
      raw_trvi = 1'b0;
      raw_trvc = 1'b0;
      raw_pv   = 1'b0;
      raw_rpop = 1'b0;
      unique case ({raw_cls_br[i], raw_cls_ret[i], raw_cls_jump[i], raw_cls_jalr[i]})
        4'b0000: ;
        4'b0001: begin
          if (G6LCCfg.BTBEntries != 0 && btb_shifted[i].valid) begin
            raw_pv = 1'b1;
            raw_cf = JumpR;
          end
        end
        4'b0010: begin
          raw_trvi = rvi_jump_i[i];
          raw_trvc = rvc_jump_i[i];
          raw_cf   = Jump;
        end
        4'b0100: begin
          if (l_ras_q.valid) begin
            raw_rpop = consumed_i[i];
            raw_pv   = 1'b1;
            raw_cf   = Return;
          end
        end
        4'b1000: begin
          if (bht_shifted[i].valid) begin
            raw_trvi = rvi_branch_i[i] & bht_shifted[i].taken;
            raw_trvc = rvc_branch_i[i] & bht_shifted[i].taken;
          end else begin
            raw_trvi = rvi_branch_i[i] & rvi_imm_i[i][G6LCCfg.VLEN-1];
            raw_trvc = rvc_branch_i[i] & rvc_imm_i[i][G6LCCfg.VLEN-1];
          end
          if (raw_trvi || raw_trvc) raw_cf = Branch;
        end
        default: ;
      endcase
      if (raw_trvc || raw_trvi) raw_pv = 1'b1;
      if (i == 0 && l_unaligned_q && rvi_jump_i[0]) begin
        raw_cf   = Jump;
        raw_trvi = 1'b1;
        raw_pv   = 1'b1;
      end
    end

`ifdef G6LC_MUT_T1_FEOVR
    logic [G6LCCfg.VLEN-1:0] ras_upd_mut;
    assign ras_upd_mut = l_base_q[i] + l_off_q[i] +
                         (rvc_call_i[i] ? G6LCCfg.VLEN'(2) : G6LCCfg.VLEN'(4));
    assign slot_ras_upd[i] = (i == 0 && l_unaligned_q && rvi_jump_i[0] && rvi_call_i[0])
                             ? ras_upd4_c[0]
                             : (raw_cls_call[i] ? ras_upd_mut : '0);
`else
    // Payload-only select (call_win[i] already gates on is_call[i] = instruction_valid[i] & raw_cls_call[i]),
    // keeping instruction_valid[i] completely off the 64-bit slot_ras_upd mux.
    for (genvar ub = 0; ub < G6LCCfg.VLEN / 8; ub++) begin : gen_ras_upd_b
      logic use_rvc_u;
      assign use_rvc_u = rvc_call_i[i] && !(i == 0 && l_unaligned_q && rvi_jump_i[0]);
      assign slot_ras_upd[i][8*ub +: 8] =
          ({8{use_rvc_u}}  & ras_upd2_c[i][8*ub +: 8]) |
          ({8{~use_rvc_u}} & ras_upd4_c[i][8*ub +: 8]);
    end
`endif

    assign cf_type[i]      = instruction_valid[i] ? raw_cf : NoCF;
    assign taken_rvi_cf[i] = instruction_valid[i] & raw_trvi;
    assign taken_rvc_cf[i] = instruction_valid[i] & raw_trvc & !(i == 0 && l_unaligned_q && rvi_jump_i[0]);
    assign slot_pred_v[i]  = instruction_valid[i] & raw_pv;
    assign slot_ras_pop[i] = instruction_valid[i] & raw_rpop & !(i == 0 && l_unaligned_q && rvi_jump_i[0]);
    assign slot_cf_v[i]    = (cf_type[i] != NoCF);
    assign slot_call_v[i]  = is_call[i];
  end

  // Lowest set index wins: direct slice OR avoids serial prefix chain.
  logic [NrInstr-1:0] pred_win, cf_win, call_win;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_cf_win
    if (i == 0) begin : gen_w0
      assign pred_win[0] = slot_pred_v[0];
      assign cf_win[0]   = slot_cf_v[0];
      assign call_win[0] = slot_call_v[0];
    end else begin : gen_wn
      assign pred_win[i] = slot_pred_v[i]  && !(|slot_pred_v[i-1:0]);
      assign cf_win[i]   = slot_cf_v[i]    && !(|slot_cf_v[i-1:0]);
      assign call_win[i] = slot_call_v[i]  && !(|slot_call_v[i-1:0]);
    end
  end

  logic pred_uncond;
  logic [NrInstr-1:0][G6LCCfg.VLEN-1:0] pred_addr_t, cf_pc_t, ras_upd_t;
  logic [NrInstr-1:0]                   pred_tagdom_t, pred_uncond_t, ras_push_t;
  for (genvar i = 0; i < NrInstr; i++) begin : gen_cf_terms
    for (genvar cb = 0; cb < G6LCCfg.VLEN / 8; cb++) begin : gen_cf_b
      logic pwin_b, cwin_b, clwin_b;
      assign pwin_b  = pred_win[i];
      assign cwin_b  = cf_win[i];
      assign clwin_b = call_win[i];
      assign pred_addr_t[i][8*cb +: 8] = {8{pwin_b}}  & slot_pred_cand[i][8*cb +: 8];
      assign cf_pc_t[i][8*cb +: 8]     = {8{cwin_b}}  & l_addr_q[i][8*cb +: 8];
      assign ras_upd_t[i][8*cb +: 8]   = {8{clwin_b}} & slot_ras_upd[i][8*cb +: 8];
    end
    assign pred_tagdom_t[i] = pred_win[i]
                              && (HypCfg.FeNextlineTagged
                                  || (cf_type[i] == JumpR && CHK_TAGGED_BTB)
                                  || (cf_type[i] == Return));
    assign pred_uncond_t[i] = pred_win[i] && (cf_type[i] != Branch) && (cf_type[i] != NoCF);
    assign ras_push_t[i]    = call_win[i] && consumed_i[i];
  end

  for (genvar rb = 0; rb < G6LCCfg.VLEN; rb++) begin : gen_cf_reduce_bit
    logic [NrInstr-1:0] pcol, ccol, rcol;
    for (genvar gi = 0; gi < NrInstr; gi++) begin : gen_c
      assign pcol[gi] = pred_addr_t[gi][rb];
      assign ccol[gi] = cf_pc_t[gi][rb];
      assign rcol[gi] = ras_upd_t[gi][rb];
    end
    assign predict_address[rb] = |pcol;
    assign sel_cf_pc[rb]       = |ccol;
    assign ras_update_d[rb]    = |rcol;
  end
  assign pred_tagdom = |pred_tagdom_t;
  assign pred_uncond = |pred_uncond_t;
  assign ras_push_d  = |ras_push_t;
  assign ras_pop_d   = |slot_ras_pop;

  logic bp_valid;
  assign bp_valid = |slot_cf_v;

  logic pred_fetchable;
  assign pred_fetchable = |(pred_win & slot_fetch);

  logic bp_fire_live;
  assign bp_fire_live = s_live && bp_valid && pred_fetchable && (|(slot_cf_v & consumed_i));

  // ------------------------------------------------------------------
  // Queue presentation (stage-S comb) — the window must be live and its
  // epoch current; dead windows present nothing
  // ------------------------------------------------------------------
  assign s_valid_o             = s_live;
  assign s_win_o               = l_valid_q;
  assign s_vaddr_o             = l_vaddr_q;
  assign s_instr_o             = l_instr_q;
  assign s_addr_o              = l_addr_q;
  assign iq_valid_o            = s_live ? instruction_valid : '0;
  assign iq_cf_type_o          = cf_type;
  assign iq_predict_address_o  = predict_address;
  assign iq_is_call_o          = is_call;
  assign iq_is_return_o        = is_return;
  // checkpoint allocation set = decoded CF class, not predicted type
  for (genvar i = 0; i < NrInstr; i++) begin : gen_bp_push_cf
    assign bp_push_cf_o[i] = s_live & (is_branch[i] | is_jump[i] | is_jalr[i] | is_return[i])
                            & consumed_i[i];
  end
  assign ras_push_o    = s_live & ras_push_d;
  assign ras_pop_o     = s_live & ras_pop_d;
  assign ras_update_o  = ras_update_d;
  assign spec_epoch_o  = l_epoch_q;
  // carry bookkeeping tracks window PRESENCE, not epoch liveness: a
  // dead-epoch completer still advertises s_carry_done_o, but the
  // frontend's restore gate is s_live-qualified, so a dead stream simply
  // leaves its eagerly-advanced carry bank untouched
  assign s_carry_done_o       = l_valid_q & l_carry_done_q;
  assign s_serving_unaligned_o = l_unaligned_q;
  // split-branch carry protection: the completing window predicted a taken
  // conditional branch at slot0 — its carry must survive for the replay
  assign s_protect_o = s_live & l_unaligned_q & (cf_type[0] == Branch) & bp_valid;
  assign s_bp_valid_o = bp_fire_live;
  assign s_predict_o  = predict_address;
  assign spec_mark_o  = s_live & (|is_branch | |is_return | |is_jalr);
  assign s_cf_pc_o    = sel_cf_pc;

  // ------------------------------------------------------------------
  // Verdict (registered) — override #2 + line training
  // ------------------------------------------------------------------
  // The recorded stream guess for the block after this window came from the
  // request-time accept (want_*_line regs / FTQ entry). Agreement = the
  // fetch stream is already headed to the predicted target.
  // Chunked 4x16b equality on l_line_target_q == predict_address + split verdict flops (<18 FO4!)
  logic guess_ok, no_live_instr, ft_arm, fallthrough_override;
  wire [63:0] lt_p = 64'(l_line_target_q);
  wire [63:0] pa_p = 64'(predict_address);
  wire lt_eq = ((lt_p[15:0] == pa_p[15:0]) & (lt_p[31:16] == pa_p[31:16])) &
               ((lt_p[47:32] == pa_p[47:32]) & (lt_p[63:48] == pa_p[63:48]));
  assign guess_ok = bp_valid & l_line_taken_q & lt_eq;
  assign no_live_instr = !(|instruction_valid);
  assign ft_arm   = HypCfg.FeNextlineTagged && s_live && l_line_taken_q &&
                    ((|consumed_i) || no_live_instr);
  assign fallthrough_override = ft_arm && !bp_fire_live;

  wire ov2_vld_d   = !flush_i && ((bp_fire_live && !guess_ok) || fallthrough_override);
  wire train_vld_d = !flush_i && s_live &&
                     (HypCfg.FeNextlineTagged ? (bp_fire_live || fallthrough_override)
                                              : ((|consumed_i) || !bp_valid));
  wire [G6LCCfg.VLEN-1:0] ov2_pc_d   = bp_fire_live ? predict_address : resume_pc_i;
  wire [G6LCCfg.VLEN-1:0] train_pc_d = {l_vaddr_q[G6LCCfg.VLEN-1:BLOCK_W],
                                        bp_fire_live
                                          ? ((l_unaligned_q && pred_win[0]) ? {(BLOCK_W-1){1'b0}}
                                                                            : sel_cf_pc[BLOCK_W-1:1])
                                          : l_vaddr_q[BLOCK_W-1:1],
                                        1'b0};
  wire train_unc_d = pred_uncond || (fallthrough_override && no_live_instr);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ov2_vld_ff
    if (!rst_ni) ov2_valid_o   <= 1'b0;
    else         ov2_valid_o   <= ov2_vld_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_train_vld_ff
    if (!rst_ni) train_valid_o <= 1'b0;
    else         train_valid_o <= train_vld_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ov2_pc_ff
    if (!rst_ni)      ov2_pc_o <= '0;
    else if (!flush_i) ov2_pc_o <= ov2_pc_d;
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_train_pay_ff
    if (!rst_ni) begin
      train_pc_o     <= '0;
      train_taken_o  <= 1'b0;
      train_target_o <= '0;
      train_tagdom_o <= 1'b0;
      train_uncond_o <= 1'b0;
    end else if (!flush_i) begin
      train_pc_o     <= train_pc_d;
      train_taken_o  <= bp_fire_live;
      train_target_o <= predict_address;
      train_tagdom_o <= pred_tagdom;
      train_uncond_o <= train_unc_d;
    end
  end
  // svt-stage: end S
  // svt-stage: class S value

//pragma translate_off
  // hyp8 T1 item 11: precomputed ras link candidates equal the
  // select-inside-add reference every cycle a call lane is present.
  int unsigned t1_feovr_n = 0;
  always_ff @(posedge clk_i) begin : p_t1_feovr_eq
    if (rst_ni) begin
      for (int i = 0; i < NrInstr; i++) begin
        logic [G6LCCfg.VLEN-1:0] ref_upd;
        ref_upd = l_base_q[i] + l_off_q[i] +
            (rvc_call_i[i] ? G6LCCfg.VLEN'(2) : G6LCCfg.VLEN'(4));
        if (is_call[i] && l_valid_q) begin
          t1_feovr_n <= t1_feovr_n + 1;
`ifndef G6LC_MUT_T1_FEOVR
          g6lc_t1_feovr_eq: assert (slot_ras_upd[i] === ref_upd)
            else $error("g6lc_fe_override: equiv ras_upd");
`endif
        end
      end
    end
  end
  final begin
    if ($test$plusargs("equiv_report"))
      $display("[equiv] g6lc_fe_override ras_upd: checked=%0d", t1_feovr_n);
  end

  // r52-B3 invariant: every cf_type!=NoCF slot also drives slot_pred_v,
  // so a live window with a CF has a non-empty pred_win; without it the
  // pre-gather slot_fetch OR would silently drop a real prediction.
  always_ff @(posedge clk_i) begin : p_feovr_predwin
    if (rst_ni && s_live) begin
      g6lc_feovr_predwin: assert (!bp_valid || |pred_win)
        else $error("g6lc_fe_override: bp_valid without a pred_win slot");
    end
  end
//pragma translate_on

//pragma translate_off
  // PHANTOM PROBE (`+phantom_probe`): a stage-S slot marked instruction_valid
  // while carrying a zero payload (addr==0 and/or instr==0) is pushed into the
  // instruction queue as a fetch_entry with address==0, which decodes to an
  // un-issuable sbe (pc=0/fu=NONE) -> IQ zombie -> iq_full -> commit deadlock.
  // Fire on the signature and dump the stage-L/realigner context that made it.
  logic ph_fe_en;
  int unsigned ph_fe_hits;
  initial begin
    ph_fe_en = $test$plusargs("phantom_probe");
    ph_fe_hits = 0;
  end
  always @(posedge clk_i) begin
    if (rst_ni && ph_fe_en && (ph_fe_hits < 64)) begin
      for (int unsigned i = 0; i < NrInstr; i++) begin
        if (s_live && instruction_valid[i] &&
            ((l_addr_q[i] == '0) || (l_instr_q[i] == '0))) begin
          ph_fe_hits = ph_fe_hits + 1;
          $display("[PHANTOM-FE] t=%0t slot=%0d l_addr=%h l_instr=%h l_vld=%b l_unal=%b l_exp=%h | iqv=%b saddr=%h sinstr=%h | rvi_jmp=%b rvc_jmp=%b rvi_call=%b rvc_call=%b rvi_br=%b rvc_br=%b",
                   $time, i, l_addr_q[i], l_instr_q[i], l_vld_q[i], l_unaligned_q,
                   l_present_exp_q,
                   iq_valid_o[i], s_addr_o[i], s_instr_o[i],
                   rvi_jump_i[i], rvc_jump_i[i], rvi_call_i[i], rvc_call_i[i],
                   rvi_branch_i[i], rvc_branch_i[i]);
        end
      end
    end
  end
//pragma translate_on

endmodule
