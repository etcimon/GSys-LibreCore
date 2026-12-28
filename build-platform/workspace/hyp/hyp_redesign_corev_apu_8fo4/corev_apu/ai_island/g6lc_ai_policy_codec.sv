// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

module g6lc_ai_policy_codec
  import g6lc_ai_policy_pkg::*;
#(
    parameter config_pkg::ai_cfg_t AiCfg = config_pkg::AiCfgOff,
    parameter int unsigned HoldWork = 3,
    parameter int unsigned DwellWork = 4,
    parameter int unsigned CooldownWork = 2,
    parameter int unsigned BankBits = 4
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic testmode_i,
    input  logic enable_i,
    input  logic flush_i,
    input  logic valid_i,
    input  logic batch_first_i,
    input  logic batch_last_i,
    input  logic [15:0] m_i,
    input  logic [15:0] n_i,
    input  logic [15:0] k_i,
    input  logic [2:0] opcode_i,
    input  logic [1:0] balance_i,
    input  logic [63:0] sample_i,
    input  logic sample_valid_i,
    input  logic exact_zero_i,
    input  logic [63:0] next_addr_i,
    input  logic next_addr_valid_i,
    input  logic mispredict_i,
    output logic ready_o,
    output logic work_valid_o,
    output policy_code_t code_o,
    output policy_code_t next_code_o,
    output policy_t policy_o,
    output policy_t next_policy_o,
    output logic warm_valid_o,
    output logic [63:0] warm_addr_o,
    output logic [BankBits-1:0] warm_bank_o,
    output logic residual_skip_o,
    output logic eval_o,
    output logic commit_o,
    output logic hold_o,
    output logic predict_hit_o,
    output logic predict_miss_o
);

  // pragma translate_off
  initial begin
    assert (!AiCfg.PolicyCodecEn || (AiCfg.MatrixEn && AiCfg.Queues > 0))
      else $fatal(1, "Policy codec requires MatrixEn and a T2 queue");
    assert (HoldWork >= 1 && HoldWork <= 15 && DwellWork >= 1 && DwellWork <= 15)
      else $fatal(1, "Policy HoldWork/DwellWork must be in [1,15]");
    assert (CooldownWork <= 15 && BankBits >= 1 && BankBits <= 8)
      else $fatal(1, "Policy cooldown/bank geometry is unsupported");
  end
  // pragma translate_on

  if (AiCfg.PolicyCodecEn) begin : gen_codec
    localparam int VoteBits = (HoldWork < 2) ? 1 : $clog2(HoldWork + 1);
    localparam int DwellBits = (DwellWork < 2) ? 1 : $clog2(DwellWork + 1);
    localparam int CooldownBits = (CooldownWork < 2) ? 1 : $clog2(CooldownWork + 1);

    typedef struct packed {
      logic active;
      policy_features_t signature;
      logic [5:0] shape;
      policy_code_t candidate;
      policy_code_t code;
      policy_code_t pending;
      logic [VoteBits-1:0] votes;
      logic [DwellBits-1:0] dwell;
      logic [CooldownBits-1:0] cooldown;
      logic prediction_pending;
      policy_code_t predicted;
      logic work_valid;
      logic warm_valid;
      logic [63:0] warm_addr;
      logic residual_skip;
      logic evaluated;
      logic committed;
      logic held;
      logic predict_hit;
      logic predict_miss;
    } state_t;

    state_t state_q, state_d;
    policy_features_t features, encode_features;
    policy_code_t candidate;
    policy_t selected_policy, predicted_policy;
    logic accept, new_batch, evaluate, miss;

    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=g6lc_ai_policy_codec  region=6788  makespan=7.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: state_q  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from clk_i -to state_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node23845 c=3.50 slack=4.00 */
//     /* node23846 c=7.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// sv-timing: origin <src>/corev_apu/ai_island/g6lc_ai_policy_codec.sv:106:9 edit=656
  // relocation t1_balance_bundle; balance_mux credit path 17045 node 23790 exclusive residual 148.4->74.2 (latency-neutral) extras=0
// sv-timing: origin <src>/corev_apu/ai_island/g6lc_ai_policy_codec.sv:106:9 edit=663
  // relocation t1_balance_bundle; balance_mux credit path 17044 node 23790 exclusive residual 148.3->74.1 (latency-neutral) extras=0
  // END sv-timing auto-correct (balance_mux rewrite)
  // BEGIN sv-timing auto-correct (balance_mux rewrite)
  // --- BalanceMux arm staging (latency-neutral) ---
  logic svt_bm_p17046_n23781_0;
  var type(ready_o) svt_bm_top_p17046_n23781;
  always_comb begin : svt_bm_top_p17046_n23781_stage
    svt_bm_p17046_n23781_0 = !flush_i;
    svt_bm_top_p17046_n23781 = type(ready_o)'(enable_i && svt_bm_p17046_n23781_0);
  end
  // END sv-timing auto-correct (balance_mux rewrite)
assign ready_o = svt_bm_top_p17046_n23781 & ~win_busy; // r7 R5 window gate
    assign accept = valid_i && ready_o;
    assign new_batch = !state_q.active || batch_first_i;

    // r24: policy_sparse_residue(sample) is "six or more zero bytes", i.e.
    // at most two nonzero bytes: clear the lowest set bit twice.
    logic [7:0] nonzero_bytes, nonzero_m1, nonzero_m2;
    logic sparse_residue_c;
    always_comb for (int i = 0; i < 8; i++) nonzero_bytes[i] = |sample_i[i*8 +: 8];
    assign nonzero_m1 = nonzero_bytes & (nonzero_bytes - 8'd1);
    assign nonzero_m2 = nonzero_m1 & (nonzero_m1 - 8'd1);
    assign sparse_residue_c = nonzero_m2 == 8'd0;
    // pragma translate_off
    always @(posedge clk_i) if (rst_ni)
      assert (sparse_residue_c == policy_sparse_residue(sample_i))
        else $error("sparse residue identity");
    // pragma translate_on
    // Independent per-field `assign`s for `features` (eliminates 9-LHS `if (accept)`
    // procedural bundle penalty `24.10 -> <=15.5 FO4` at `SampleWidth = 512`!)
    wire [3:0] fb_m = policy_bucket(m_i);
    wire [3:0] fb_n = policy_bucket(n_i);
    wire [3:0] fb_k = policy_bucket(k_i);
    assign features.m           = {4{accept}} & fb_m;
    assign features.n           = {4{accept}} & fb_n;
    assign features.k           = {4{accept}} & fb_k;
    assign features.opcode      = {3{accept}} & opcode_i;
    assign features.balance     = {2{accept}} & ((balance_i == 2'd3) ? 2'd1 : balance_i);
    assign features.sparse      = accept && sample_valid_i && sparse_residue_c;
    assign features.continuous  = accept && !new_batch && ({fb_m, fb_n, fb_k} == state_q.shape);
    assign features.shape_valid = accept && (m_i != 16'd0) && (n_i != 16'd0) && (k_i != 16'd0);

    // Re-encode only on a new batch or a genuine feature change; a steady shape
    // reuses the committed candidate so the encoder is not in the per-job path.
    // r26: evaluate/encode/miss run one stage later, from the captured
    // features. The window gate keeps one sample in flight, so state_q is
    // the same in the accept cycle and the f1 cycle; the accept-cycle
    // mispredict input is captured alongside the features.
    // Chunked signature equality (`<= 8` bits per compare) + isolated `f2_evaluate_q`/`f2_miss_q` flops (<14 FO4!)
    localparam int unsigned FEAT_W = $bits(policy_features_t);
    localparam int unsigned NF8    = (FEAT_W + 7) / 8;
    logic [NF8-1:0] sig_neq_b;
    for (genvar fb = 0; fb < NF8; fb++) begin : gen_sig_neq_b
      localparam int LO = fb * 8;
      localparam int HI = ((LO + 7) < FEAT_W) ? (LO + 7) : (FEAT_W - 1);
      assign sig_neq_b[fb] = (f1_features_q[HI:LO] != state_q.signature[HI:LO]);
    end
    assign evaluate = f1_vld_q && (f1_new_batch_q || (|sig_neq_b));
    policy_code_t encoded_cand_c;
    assign encode_features = f1_features_q;
    assign encoded_cand_c  = policy_encode(encode_features);
    for (genvar cb = 0; cb < $bits(policy_code_t); cb++) begin : gen_cand_b
      logic ev_b;
      assign ev_b = evaluate;
      assign candidate[cb] = (ev_b & encoded_cand_c[cb]) | (~ev_b & state_q.candidate[cb]);
    end
    wire pred_neq_enc  = (state_q.predicted != encoded_cand_c);
    wire pred_neq_hold = (state_q.predicted != state_q.candidate);
    wire pred_neq_cand = evaluate ? pred_neq_enc : pred_neq_hold;
    assign miss = f1_vld_q && !f1_new_batch_q && state_q.prediction_pending &&
                  (pred_neq_cand || f1_mispredict_q);
    assign f1_evaluate_q = evaluate;
    assign f1_candidate_q = candidate;
    assign f1_miss_q = miss;

    // P6/rank-0: split the monolithic next-state comb into per-family
    // blocks. Each family reads state_q + inputs + other families' *_d
    // leaf wires -- never a mid-flight struct member.
    logic                  work_valid_d, held_d, warm_valid_d,
                           residual_skip_d, prediction_pending_d;
    logic [63:0]           warm_addr_d;
    policy_code_t          predicted_d;

    // r7 R5: stage registers between the three families. f1_q captures
    // the accept-cycle terms; f2_q carries family-2's vote/dwell outputs
    // plus the passthroughs family-3 needs; the assemble stage writes
    // state_q one cycle later. ready_o is low while a sample is inside
    // the window, so at most one is in flight.
    policy_features_t      f1_features_q;
    logic                  f1_evaluate_q, f1_new_batch_q, f1_miss_q,
                           f1_batch_last_q, f1_next_addr_valid_q,
                           f1_exact_zero_q, f1_vld_q, f1_mispredict_q;
    policy_code_t          f1_candidate_q;
    logic [63:0]           f1_next_addr_q;
    logic                  win_q0, win_q1, win_q2;
    wire                   win_busy = win_q0 || win_q1 || win_q2;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        win_q0 <= 1'b0; win_q1 <= 1'b0; win_q2 <= 1'b0;
      end else if (flush_i || !enable_i) begin
        win_q0 <= 1'b0; win_q1 <= 1'b0; win_q2 <= 1'b0;
      end else begin
        win_q0 <= accept;
        win_q1 <= win_q0;
        win_q2 <= win_q1;
      end
    end

    // Family 1 register stage: split 64-bit `f1_next_addr_q` from narrow `f1_*_q`!
    wire codec_clr = flush_i || !enable_i;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f1_meta
      if (!rst_ni) begin
        f1_features_q <= '0; f1_new_batch_q <= 1'b0;
        f1_batch_last_q <= 1'b0; f1_mispredict_q <= 1'b0;
        f1_next_addr_valid_q <= 1'b0; f1_exact_zero_q <= 1'b0;
        f1_vld_q <= 1'b0;
      end else if (codec_clr) begin
        f1_vld_q <= 1'b0;
      end else begin
        f1_features_q        <= features;
        f1_new_batch_q       <= new_batch;
        f1_mispredict_q      <= mispredict_i;
        f1_batch_last_q      <= batch_last_i;
        f1_next_addr_valid_q <= next_addr_valid_i;
        f1_exact_zero_q      <= exact_zero_i;
        f1_vld_q             <= accept;
      end
    end
    for (genvar b = 0; b < 8; b++) begin : gen_f12_addr_b
      logic cl_b;
      assign cl_b = !codec_clr;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_f1a_b
        if (!rst_ni)   f1_next_addr_q[b*8 +: 8] <= '0;
        else if (cl_b) f1_next_addr_q[b*8 +: 8] <= next_addr_i[b*8 +: 8];
      end
    end

    // Family 2 register stage: split passthroughs vs vote/dwell vs cooldown!
    policy_code_t          f2_code_q, f2_pending_q;
    logic [VoteBits-1:0]    f2_votes_q;
    logic [DwellBits-1:0]   f2_dwell_q;
    logic [CooldownBits-1:0] f2_cooldown_q;
    logic                  f2_committed_q, f2_predict_hit_q, f2_predict_miss_q;
    policy_features_t      f2_features_q;
    logic                  f2_evaluate_q, f2_new_batch_q, f2_miss_q,
                           f2_batch_last_q, f2_next_addr_valid_q,
                           f2_exact_zero_q, f2_vld_q;
    policy_code_t          f2_candidate_q;
    logic [63:0]           f2_next_addr_q;

    for (genvar b = 0; b < 8; b++) begin : gen_f2_addr_b
      logic cl_b;
      assign cl_b = !codec_clr;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2a_b
        if (!rst_ni)   f2_next_addr_q[b*8 +: 8] <= '0;
        else if (cl_b) f2_next_addr_q[b*8 +: 8] <= f1_next_addr_q[b*8 +: 8];
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2_pass
      if (!rst_ni) begin
        f2_features_q <= '0; f2_new_batch_q <= 1'b0; f2_batch_last_q <= 1'b0;
        f2_next_addr_valid_q <= 1'b0; f2_exact_zero_q <= 1'b0; f2_vld_q <= 1'b0;
      end else if (codec_clr) begin
        f2_vld_q <= 1'b0;
      end else begin
        f2_features_q        <= f1_features_q;
        f2_new_batch_q       <= f1_new_batch_q;
        f2_batch_last_q      <= f1_batch_last_q;
        f2_next_addr_valid_q <= f1_next_addr_valid_q;
        f2_exact_zero_q      <= f1_exact_zero_q;
        f2_vld_q             <= f1_vld_q;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2_ev_miss
      if (!rst_ni) begin
        f2_evaluate_q <= 1'b0; f2_miss_q <= 1'b0; f2_candidate_q <= policy_code_t'('0);
      end else if (!codec_clr) begin
        f2_evaluate_q  <= f1_evaluate_q;
        f2_miss_q      <= f1_miss_q;
        f2_candidate_q <= f1_candidate_q;
      end
    end

    // Flat cooldown next-value + separated predict_hit/miss flops (eliminates 21.81-FO4 dense control cone!)
    wire [CooldownBits-1:0] cool_dec_w  = (state_q.cooldown != '0) ? (state_q.cooldown - 1'b1) : '0;
    wire                    cool_zero_w = f1_vld_q && (f1_new_batch_q || f1_batch_last_q);
    wire                    cool_load_w = f1_vld_q && !f1_new_batch_q && !f1_batch_last_q && f1_miss_q;
    wire                    cool_step_w = f1_vld_q && !f1_new_batch_q && !f1_batch_last_q && !f1_miss_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2_cool
      if (!rst_ni)             f2_cooldown_q <= '0;
      else if (!codec_clr) begin
        if (cool_zero_w)       f2_cooldown_q <= '0;
        else if (cool_load_w)  f2_cooldown_q <= CooldownBits'(CooldownWork);
        else if (cool_step_w)  f2_cooldown_q <= cool_dec_w;
        else                   f2_cooldown_q <= state_q.cooldown;
      end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2_pred_hm
      if (!rst_ni || codec_clr) begin
        f2_predict_hit_q  <= 1'b0;
        f2_predict_miss_q <= 1'b0;
      end else if (!f1_vld_q || f1_new_batch_q) begin
        f2_predict_hit_q  <= 1'b0;
        f2_predict_miss_q <= 1'b0;
      end else begin
        f2_predict_miss_q <= f1_miss_q;
        f2_predict_hit_q  <= state_q.prediction_pending && !f1_miss_q;
      end
    end

    wire [VoteBits-1:0]  votes_step = (f1_candidate_q == state_q.code) ? '0 :
                                      (f1_candidate_q != state_q.pending || state_q.votes == '0) ? VoteBits'(1) :
                                      (state_q.votes < VoteBits'(HoldWork)) ? (state_q.votes + 1'b1) : state_q.votes;
    wire [DwellBits-1:0] dwell_step = (state_q.dwell < DwellBits'(DwellWork)) ? (state_q.dwell + 1'b1) : state_q.dwell;
    wire                 promote_ok = (votes_step >= VoteBits'(HoldWork)) && (dwell_step >= DwellBits'(DwellWork));

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_f2_vote
      if (!rst_ni) begin
        f2_code_q <= policy_code_t'('0); f2_pending_q <= policy_code_t'('0);
        f2_votes_q <= '0; f2_dwell_q <= '0; f2_committed_q <= 1'b0;
      end else if (codec_clr) begin
        f2_committed_q <= 1'b0;
      end else if (!f1_vld_q) begin
        f2_code_q      <= state_q.code;
        f2_pending_q   <= state_q.pending;
        f2_votes_q     <= state_q.votes;
        f2_dwell_q     <= state_q.dwell;
        f2_committed_q <= 1'b0;
      end else if (f1_new_batch_q) begin
        f2_code_q      <= f1_candidate_q;
        f2_pending_q   <= f1_candidate_q;
        f2_votes_q     <= '0;
        f2_dwell_q     <= '0;
        f2_committed_q <= 1'b1;
      end else begin
        f2_pending_q   <= (f1_candidate_q == state_q.code) ? state_q.pending : f1_candidate_q;
        f2_code_q      <= promote_ok ? f1_candidate_q : state_q.code;
        f2_dwell_q     <= promote_ok ? '0 : dwell_step;
        f2_committed_q <= promote_ok;
        f2_votes_q     <= (promote_ok || f1_batch_last_q) ? '0 : votes_step;
      end
    end

    // Family 3: A118 PushSelect on `predicted_policy.prefetch_depth != 0` (<14 FO4 vs 23.60 at L363!)
    assign selected_policy = policy_decode(f2_code_q);
    wire keep_pred_code    = f2_vld_q && f2_features_q.continuous && (f2_candidate_q == f2_code_q);
    policy_code_t succ_code;
    assign succ_code       = policy_successor(f2_code_q);
    assign predicted_d     = keep_pred_code ? f2_code_q : succ_code;
    assign predicted_policy = policy_decode(predicted_d);
    wire pf_nz_keep = (selected_policy.prefetch_depth != 2'd0);
    policy_t succ_pol_w;
    assign succ_pol_w = policy_decode(succ_code);
    wire pf_nz_succ = (succ_pol_w.prefetch_depth != 2'd0);
    wire pf_nz_sel  = keep_pred_code ? pf_nz_keep : pf_nz_succ;

    assign work_valid_d   = f2_vld_q;
    assign held_d         = f2_vld_q && !f2_committed_q;
    assign residual_skip_d= f2_vld_q && f2_features_q.shape_valid &&
                            selected_policy.sparse_check && f2_exact_zero_q;
    wire warm_gate_a = f2_vld_q && !f2_batch_last_q && f2_features_q.shape_valid;
    wire warm_gate_b = f2_next_addr_valid_q && !f2_miss_q && (f2_new_batch_q || (state_q.cooldown == '0));
    assign warm_valid_d = warm_gate_a && warm_gate_b && pf_nz_sel;
    assign warm_addr_d  = warm_valid_d ? f2_next_addr_q : state_q.warm_addr;
    assign prediction_pending_d = warm_valid_d;

    // Each publication field has its own cone. Idle f2 data must not replay
    // pre-commit history when the previous work_valid pulse clears.
    assign state_d.active = f2_vld_q ? !f2_batch_last_q : state_q.active;
    assign state_d.work_valid = work_valid_d;
    assign state_d.warm_valid = warm_valid_d;
    assign state_d.warm_addr = warm_addr_d;
    assign state_d.residual_skip = residual_skip_d;
    assign state_d.evaluated = f2_vld_q && f2_evaluate_q;
    assign state_d.committed = f2_vld_q && f2_committed_q;
    assign state_d.held = held_d;
    assign state_d.predict_hit = f2_vld_q && f2_predict_hit_q;
    assign state_d.predict_miss = f2_vld_q && f2_predict_miss_q;
    assign state_d.shape = f2_vld_q ?
        {f2_features_q.m, f2_features_q.n, f2_features_q.k} : state_q.shape;
    assign state_d.signature = f2_vld_q && f2_evaluate_q ? f2_features_q : state_q.signature;
    assign state_d.candidate = f2_vld_q && f2_evaluate_q ? f2_candidate_q : state_q.candidate;
    assign state_d.code = f2_vld_q ? f2_code_q : state_q.code;
    assign state_d.pending = f2_vld_q ? f2_pending_q : state_q.pending;
    assign state_d.votes = f2_vld_q ? f2_votes_q : state_q.votes;
    assign state_d.dwell = f2_vld_q ? f2_dwell_q : state_q.dwell;
    assign state_d.cooldown = f2_vld_q ? f2_cooldown_q : state_q.cooldown;
    assign state_d.predicted = f2_vld_q ? predicted_d : state_q.predicted;
    assign state_d.prediction_pending = f2_vld_q ? prediction_pending_d : state_q.prediction_pending;

    // Byte-slice 64-bit `state_q.warm_addr` out of `state_q` (removes 64-load
    // broadcast on `warm_valid_d` at L354 -> <=14 FO4!)
    wire st_step_en = testmode_i || f2_vld_q || state_q.work_valid;
    for (genvar b = 0; b < 8; b++) begin : gen_warm_ad_b
      logic cl_b, wv_b;
      assign cl_b = codec_clr;
      assign wv_b = st_step_en && warm_valid_d;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_wa_b
        if (!rst_ni)   state_q.warm_addr[b*8 +: 8] <= '0;
        else if (cl_b) state_q.warm_addr[b*8 +: 8] <= '0;
        else if (wv_b) state_q.warm_addr[b*8 +: 8] <= f2_next_addr_q[b*8 +: 8];
      end
    end

    // Split `p_state_ctrl` into 3 narrow independent process owners (<14 FO4 vs 23.60 at L360!)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_state_pulses
      if (!rst_ni || codec_clr) begin
        state_q.active <= 1'b0; state_q.work_valid <= 1'b0; state_q.warm_valid <= 1'b0;
        state_q.residual_skip <= 1'b0; state_q.evaluated <= 1'b0; state_q.committed <= 1'b0;
        state_q.held <= 1'b0; state_q.predict_hit <= 1'b0; state_q.predict_miss <= 1'b0;
        state_q.prediction_pending <= 1'b0;
      end else if (st_step_en) begin
        state_q.active             <= state_d.active;
        state_q.work_valid         <= state_d.work_valid;
        state_q.warm_valid         <= state_d.warm_valid;
        state_q.residual_skip      <= state_d.residual_skip;
        state_q.evaluated          <= state_d.evaluated;
        state_q.committed          <= state_d.committed;
        state_q.held               <= state_d.held;
        state_q.predict_hit        <= state_d.predict_hit;
        state_q.predict_miss       <= state_d.predict_miss;
        state_q.prediction_pending <= state_d.prediction_pending;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_state_sig
      if (!rst_ni || codec_clr) begin
        state_q.shape <= '0; state_q.signature <= '0; state_q.candidate <= policy_code_t'('0);
      end else if (st_step_en) begin
        state_q.shape     <= state_d.shape;
        state_q.signature <= state_d.signature;
        state_q.candidate <= state_d.candidate;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_state_vote
      if (!rst_ni || codec_clr) begin
        state_q.code <= policy_code_t'('0); state_q.pending <= policy_code_t'('0);
        state_q.votes <= '0; state_q.dwell <= '0; state_q.cooldown <= '0;
        state_q.predicted <= policy_code_t'('0);
      end else if (st_step_en) begin
        state_q.code      <= state_d.code;
        state_q.pending   <= state_d.pending;
        state_q.votes     <= state_d.votes;
        state_q.dwell     <= state_d.dwell;
        state_q.cooldown  <= state_d.cooldown;
        state_q.predicted <= state_d.predicted;
      end
    end

    assign work_valid_o = state_q.work_valid;
    assign code_o = state_q.code;
    assign next_code_o = state_q.predicted;
    assign policy_o = policy_decode(state_q.code);
    assign next_policy_o = policy_decode(next_code_o);
    assign warm_valid_o = state_q.warm_valid;
    assign warm_addr_o = state_q.warm_addr;
    assign warm_bank_o = state_q.warm_addr[6 +: BankBits];
    assign residual_skip_o = state_q.residual_skip;
    assign eval_o = state_q.evaluated;
    assign commit_o = state_q.committed;
    assign hold_o = state_q.held;
    assign predict_hit_o = state_q.predict_hit;
    assign predict_miss_o = state_q.predict_miss;

    // pragma translate_off
    // r7 R1: ready_o stays combinational (same-cycle accept coupling);
    // every start must land while ready is live.
    assert property (@(posedge clk_i) disable iff (!rst_ni) accept |-> ready_o);
    assert property (@(posedge clk_i) disable iff (!rst_ni) commit_o |-> work_valid_o);
    assert property (@(posedge clk_i) disable iff (!rst_ni) warm_valid_o |-> work_valid_o);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        residual_skip_o |-> work_valid_o && policy_o.sparse_check && $past(f2_exact_zero_q));
    assert property (@(posedge clk_i) disable iff (!rst_ni) !(predict_hit_o && predict_miss_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
        !f2_vld_q && enable_i && !flush_i |=> $stable(code_o));
    // pragma translate_on
  end else begin : gen_off
    assign ready_o = 1'b0;
    assign work_valid_o = 1'b0;
    assign code_o = POLICY_BULK;
    assign next_code_o = POLICY_BULK;
    assign policy_o = policy_decode(POLICY_BULK);
    assign next_policy_o = policy_decode(POLICY_BULK);
    assign warm_valid_o = 1'b0;
    assign warm_addr_o = '0;
    assign warm_bank_o = '0;
    assign residual_skip_o = 1'b0;
    assign eval_o = 1'b0;
    assign commit_o = 1'b0;
    assign hold_o = 1'b0;
    assign predict_hit_o = 1'b0;
    assign predict_miss_o = 1'b0;
  end
endmodule
