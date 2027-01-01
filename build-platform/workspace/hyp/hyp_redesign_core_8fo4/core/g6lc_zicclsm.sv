// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// hyp8 port of core/g6lc_zicclsm.sv (89d3dadd0). Config type adapted
// cva6_cfg_t/CVA6Cfg -> g6lc_cfg_t/G6LCCfg; ariane_pkg -> g6lc_core_pkg.
//
// Zicclsm two-beat LSU splitter. Intra-word misaligned LS use the existing
// BE/shift path. Accesses that wrap the XLEN word become two sequential
// beats. AMOs / LR/SC / AMOCAS / CBO stay outside this module (they trap).
// Off-config is a wire (bit-identical).

module g6lc_zicclsm
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type lsu_ctrl_t = logic,
    parameter type exception_t = logic
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        flush_i,
    input  lsu_ctrl_t   ctrl_i,
    output lsu_ctrl_t   ctrl_o,
    input  logic        pop_ld_fu_i,
    input  logic        pop_st_fu_i,
    output logic        pop_ld_byp_o,
    output logic        pop_st_byp_o,
    input  logic        ld_valid_fu_i,
    input  logic [G6LCCfg.XLEN-1:0] ld_result_fu_i,
    input  exception_t  ld_ex_fu_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] ld_tid_fu_i,
    output logic        ld_valid_o,
    output logic [G6LCCfg.XLEN-1:0] ld_result_o,
    output exception_t  ld_ex_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] ld_tid_o,
    input  logic        st_valid_fu_i,
    input  logic [G6LCCfg.XLEN-1:0] st_result_fu_i,
    input  exception_t  st_ex_fu_i,
    input  logic [G6LCCfg.TRANS_ID_BITS-1:0] st_tid_fu_i,
    output logic        st_valid_o,
    output logic [G6LCCfg.XLEN-1:0] st_result_o,
    output exception_t  st_ex_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] st_tid_o,
    input  logic        ld_head_checked_i,
    input  logic        lu_replay_fu_i,
    output logic        ld_replay_o,
    output logic [G6LCCfg.TRANS_ID_BITS-1:0] ld_replay_id_o
);
  localparam int unsigned W = G6LCCfg.IS_XLEN64 ? 8 : 4;

  function automatic logic wraps(input logic [2:0] off, input logic [1:0] sz);
    unique case (sz)
      2'b00:   wraps = 1'b0;
      2'b01:   wraps = (off == 3'(W - 1));
      2'b10:   wraps = (32'(unsigned'(off)) > unsigned'(W - 4));
      default: wraps = (off != 3'b000);
    endcase
  endfunction

  function automatic logic [G6LCCfg.XLEN-1:0] finish_load(
      input fu_op op, input logic [63:0] assembled);
    unique case (op)
      LB, HLV_B:
        finish_load = {{G6LCCfg.XLEN - 8{assembled[7]}}, assembled[7:0]};
      LBU, HLV_BU:
        finish_load = {{G6LCCfg.XLEN - 8{1'b0}}, assembled[7:0]};
      LH, HLV_H:
        finish_load = {{G6LCCfg.XLEN - 16{assembled[15]}}, assembled[15:0]};
      FLH:
        finish_load = {{G6LCCfg.XLEN - 16{1'b1}}, assembled[15:0]};
      LHU, HLV_HU, HLVX_HU:
        finish_load = {{G6LCCfg.XLEN - 16{1'b0}}, assembled[15:0]};
      LW, HLV_W:
        finish_load = {{G6LCCfg.XLEN - 32{assembled[31]}}, assembled[31:0]};
      FLW:
        finish_load = {{G6LCCfg.XLEN - 32{1'b1}}, assembled[31:0]};
      LWU, HLV_WU, HLVX_WU:
        finish_load = {{G6LCCfg.XLEN - 32{1'b0}}, assembled[31:0]};
      default:
        finish_load = assembled[G6LCCfg.XLEN-1:0];
    endcase
  endfunction

  if (!G6LCCfg.RVZicclsm) begin : gen_off
    assign ctrl_o        = ctrl_i;
    assign pop_ld_byp_o  = pop_ld_fu_i;
    assign pop_st_byp_o  = pop_st_fu_i;
    assign ld_valid_o    = ld_valid_fu_i;
    assign ld_result_o   = ld_result_fu_i;
    assign ld_ex_o       = ld_ex_fu_i;
    assign ld_tid_o      = ld_tid_fu_i;
    assign st_valid_o    = st_valid_fu_i;
    assign st_result_o   = st_result_fu_i;
    assign st_ex_o       = st_ex_fu_i;
    assign st_tid_o      = st_tid_fu_i;
    assign ld_replay_o    = 1'b0;
    assign ld_replay_id_o = '0;
  end else begin : gen_on
    typedef enum logic [2:0] {
      IDLE,
      B0_ACTIVE,
      B0_WAIT,
      B1_ACTIVE,
      B1_WAIT
    } state_e;
    state_e state_q, state_d;
    lsu_ctrl_t orig_q, orig_d;
    logic [G6LCCfg.XLEN-1:0] beat0_data_q, beat0_data_d;
    logic [2:0] off, off_q, off_d;
    logic [1:0] sz;
    logic [3:0] n0, n1, n0_q, n0_d, n1_q, n1_d;
    logic split_now;
    lsu_ctrl_t beat0, beat1;
    logic [63:0] b0_in64, b0_aligned, b1_assembled, st_b1_data;
    logic is_load;
    logic ld_match, st_match, ld_match_idle, st_match_idle;
    logic [2:0] off_eff;
    logic hold_v_q, hold_v_d;
    logic [63:0] hold_r_q, hold_r_d;
    fu_op        hold_op_q, hold_op_d;
    logic [G6LCCfg.TRANS_ID_BITS-1:0] hold_tid_q, hold_tid_d;

    assign off = ctrl_i.vaddr[2:0];
    assign off_eff = (state_q == IDLE) ? off : off_q;
    assign sz = extract_transfer_size(ctrl_i.operation);
    assign n0 = 4'(W) - {1'b0, off};
    assign n1 = 4'(1 << unsigned'(sz)) - n0;

    // Evaluate per-size offset wrap conditions in parallel with single-table
    // opcode decode, and provide dedicated `split_orig` / `split_ctrl` /
    // `split_fsm` copies so `split_fsm -> ld_valid_o` never pays a 320-bit
    // struct select-broadcast load across `orig_d` and `ctrl_o`.
    logic wrap_sz1, wrap_sz2, wrap_sz3, op_wraps_fast, fu_ls;
    assign wrap_sz1 = (off == 3'(W - 1));
    assign wrap_sz2 = (32'(unsigned'(off)) > unsigned'(W - 4));
    assign wrap_sz3 = (off != 3'b000);
    assign fu_ls    = (ctrl_i.fu == LOAD) || (ctrl_i.fu == STORE);
    always_comb begin : p_op_wraps
      unique case (ctrl_i.operation)
        LH:      op_wraps_fast = wrap_sz1;
        LHU:     op_wraps_fast = wrap_sz1;
        HLV_H:   op_wraps_fast = wrap_sz1;
        HLV_HU:  op_wraps_fast = wrap_sz1;
        HLVX_HU: op_wraps_fast = wrap_sz1;
        SH:      op_wraps_fast = wrap_sz1;
        HSV_H:   op_wraps_fast = wrap_sz1;
        FLH:     op_wraps_fast = wrap_sz1;
        FSH:     op_wraps_fast = wrap_sz1;
        LW:      op_wraps_fast = wrap_sz2;
        LWU:     op_wraps_fast = wrap_sz2;
        HLV_W:   op_wraps_fast = wrap_sz2;
        HLV_WU:  op_wraps_fast = wrap_sz2;
        HLVX_WU: op_wraps_fast = wrap_sz2;
        SW:      op_wraps_fast = wrap_sz2;
        HSV_W:   op_wraps_fast = wrap_sz2;
        FLW:     op_wraps_fast = wrap_sz2;
        FSW:     op_wraps_fast = wrap_sz2;
        LD:      op_wraps_fast = wrap_sz3;
        HLV_D:   op_wraps_fast = wrap_sz3;
        SD:      op_wraps_fast = wrap_sz3;
        HSV_D:   op_wraps_fast = wrap_sz3;
        FLD:     op_wraps_fast = wrap_sz3;
        FSD:     op_wraps_fast = wrap_sz3;
        default: op_wraps_fast = 1'b0;
      endcase
    end
    assign split_now = ctrl_i.valid && fu_ls && !ctrl_i.is_speculative_load_miss && op_wraps_fast;
    //pragma translate_off
    always_ff @(posedge clk_i) if (rst_ni) begin
      assert (split_now === (ctrl_i.valid && zicclsm_eligible(ctrl_i.operation, ctrl_i.fu) &&
                             !ctrl_i.is_speculative_load_miss && wraps(off, sz)))
        else $error("g6lc_zicclsm: split_now fast-decode mismatch");
    end
    //pragma translate_on
    assign is_load = orig_q.fu == LOAD;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
    assign ld_match      = is_load && ld_valid_fu_i;
    assign st_match      = !is_load && st_valid_fu_i;
    assign ld_match_idle = 1'b0;
    assign st_match_idle = 1'b0;
`else
    assign ld_match      = is_load && ld_valid_fu_i && (ld_tid_fu_i == orig_q.trans_id);
    assign st_match      = !is_load && st_valid_fu_i && (st_tid_fu_i == orig_q.trans_id);
    assign ld_match_idle = (ctrl_i.fu == LOAD) && ld_valid_fu_i && (ld_tid_fu_i == ctrl_i.trans_id);
    assign st_match_idle = (ctrl_i.fu == STORE) && st_valid_fu_i && (st_tid_fu_i == ctrl_i.trans_id);
`endif

    // Pre-split b0_aligned_i (using off) vs b0_aligned_q (using off_q) so beat0_data_d
    // muxes ready bytes instead of chaining state_q -> off_eff -> 8:1 mux -> b0_ld_hit mux!
    assign b0_in64 = 64'(ld_result_fu_i);
    logic [63:0] b0_q64, orig_data64, b0_aligned_i, b0_aligned_q;
    assign b0_q64      = 64'(beat0_data_q);
    assign orig_data64 = 64'(orig_q.data);
    wire [63:0] rot_i_s0 = off[0]   ? {b0_in64[7:0],   b0_in64[63:8]}   : b0_in64;
    wire [63:0] rot_i_s1 = off[1]   ? {rot_i_s0[15:0], rot_i_s0[63:16]} : rot_i_s0;
    assign b0_aligned_i  = off[2]   ? {rot_i_s1[31:0], rot_i_s1[63:32]} : rot_i_s1;

    wire [63:0] rot_q_s0 = off_q[0] ? {b0_in64[7:0],   b0_in64[63:8]}   : b0_in64;
    wire [63:0] rot_q_s1 = off_q[1] ? {rot_q_s0[15:0], rot_q_s0[63:16]} : rot_q_s0;
    assign b0_aligned_q  = off_q[2] ? {rot_q_s1[31:0], rot_q_s1[63:32]} : rot_q_s1;

    for (genvar b = 0; b < 8; b++) begin : gen_byte_mux
      wire [2:0] b1_src = 3'(b) - n0_q[2:0];
      wire [2:0] st_src = 3'(b) + n0_q[2:0];
      assign b1_assembled[b*8 +: 8] = (4'(b) < n0_q)
          ? b0_q64[b*8 +: 8]
          : b0_in64[b1_src*8 +: 8];
      assign st_b1_data[b*8 +: 8] = ((4'(b) + n0_q) < 4'd8)
          ? orig_data64[st_src*8 +: 8]
          : 8'h00;
    end
    assign b0_aligned = (state_q == IDLE) ? b0_aligned_i : b0_aligned_q;

    wire [G6LCCfg.VLEN-1:0] b1_ld_vaddr = {orig_q.vaddr[G6LCCfg.VLEN-1:3], 3'b000} + G6LCCfg.VLEN'(W);
    wire [G6LCCfg.VLEN-1:0] b1_st_vaddr = orig_q.vaddr + G6LCCfg.VLEN'(n0_q);
    logic [7:0] b0_st_be_q, b1_st_be_q, b0_st_be_i;
    for (genvar b = 0; b < 8; b++) begin : gen_st_be_masks
      assign b0_st_be_q[b] = (4'(b) >= {1'b0, orig_q.vaddr[2:0]}) &&
                             (4'(b) <  ({1'b0, orig_q.vaddr[2:0]} + n0_q));
      assign b1_st_be_q[b] = (4'(b) < n1_q);
      assign b0_st_be_i[b] = (b < W) ? (3'(b) >= off) : 1'b0;
    end
    wire miss_comb = orig_q.is_speculative_load_miss | ctrl_i.is_speculative_load_miss;

    always_comb begin : p_beat0
      beat0        = orig_q;
      beat0.valid  = 1'b1;
      beat0.is_speculative_load_miss = miss_comb;
      if (is_load) begin
        beat0.vaddr     = {orig_q.vaddr[G6LCCfg.VLEN-1:3], 3'b000};
        beat0.operation = G6LCCfg.IS_XLEN64 ? LD : LWU;
        beat0.be        = '1;
      end else begin
        beat0.be = b0_st_be_q;
      end
    end

    always_comb begin : p_beat1
      beat1        = orig_q;
      beat1.valid  = 1'b1;
      beat1.is_speculative_load_miss = miss_comb;
      if (is_load) begin
        beat1.vaddr     = b1_ld_vaddr;
        beat1.operation = G6LCCfg.IS_XLEN64 ? LD : LWU;
        beat1.be        = '1;
      end else begin
        beat1.vaddr = b1_st_vaddr;
        beat1.data  = G6LCCfg.XLEN'(st_b1_data);
        beat1.be    = b1_st_be_q;
      end
    end

    // Separate `split_orig`, `split_ctrl`, and `split_fsm` strobes isolate the
    // ~160-bit `orig_d` and ~160-bit `ctrl_o` mux loads from the FSM/completion cone.
    logic split_orig_go, split_ctrl_go, split_ctrl_rep, split_fsm_go, split_fsm_rep;
`ifndef G6LC_MUT_ZICCLSM_UNCHECKED_SPLIT
    wire unchk_ld_blk = G6LCCfg.OoOEn && fu_ls && !ld_head_checked_i;
`else
    wire unchk_ld_blk = 1'b0;
`endif
    wire split_base_ok  = (state_q == IDLE) && !hold_v_q && ctrl_i.valid &&
                          fu_ls && !ctrl_i.is_speculative_load_miss;
    assign split_orig_go  = split_base_ok && !unchk_ld_blk && op_wraps_fast;
    assign split_ctrl_go  = split_base_ok && !unchk_ld_blk && op_wraps_fast;
    assign split_ctrl_rep = split_base_ok &&  unchk_ld_blk && op_wraps_fast;
    assign split_fsm_go   = split_base_ok && !unchk_ld_blk && op_wraps_fast;
    assign split_fsm_rep  = split_base_ok &&  unchk_ld_blk && op_wraps_fast;

    assign orig_d = split_orig_go ? ctrl_i : orig_q;
    assign off_d  = split_orig_go ? off    : off_q;
    assign n0_d   = split_orig_go ? n0     : n0_q;
    assign n1_d   = split_orig_go ? n1     : n1_q;

    lsu_ctrl_t ctrl_idle_split;
    always_comb begin : p_ctrl_idle_split
      ctrl_idle_split = ctrl_i;
      if (ctrl_i.fu == LOAD) begin
        ctrl_idle_split.vaddr     = {ctrl_i.vaddr[G6LCCfg.VLEN-1:3], 3'b000};
        ctrl_idle_split.operation = G6LCCfg.IS_XLEN64 ? LD : LWU;
        ctrl_idle_split.be        = '1;
      end else begin
        ctrl_idle_split.be = b0_st_be_i;
      end
    end

    always_comb begin : p_ctrl_out
      unique case (state_q)
        IDLE:      ctrl_o = split_ctrl_go ? ctrl_idle_split : ctrl_i;
        B0_ACTIVE: ctrl_o = beat0;
        B1_ACTIVE: ctrl_o = beat1;
        default:   ctrl_o = orig_q;
      endcase
      if (flush_i ||
          ((state_q == IDLE) && (hold_v_q || split_ctrl_rep)) ||
          (state_q == B0_WAIT) || (state_q == B1_WAIT)) begin
        ctrl_o.valid = 1'b0;
      end
    end

    // Direct 2-hop cones off op_wraps_fast (zero multi-assign hop chain!)
    wire st_idle   = (state_q == IDLE);
    wire st_b0a    = (state_q == B0_ACTIVE);
    wire st_b0w    = (state_q == B0_WAIT);
    wire st_b1a    = (state_q == B1_ACTIVE);
    wire st_b1w    = (state_q == B1_WAIT);
    wire wait_miss = (st_b0w | st_b1w) & ctrl_i.is_speculative_load_miss;

    wire idle_ld_pre = split_base_ok & ~unchk_ld_blk & ~lu_replay_fu_i & ld_match_idle;
    wire idle_st_pre = split_base_ok & ~unchk_ld_blk & st_match_idle;
    wire b0a_ld_rep  = st_b0a & is_load & lu_replay_fu_i;
    wire b1a_ld_rep  = st_b1a & is_load & lu_replay_fu_i;

    wire b0_ld_hit_q = ((st_b0a & ~b0a_ld_rep) | st_b0w) & ld_match;
    wire b0_ld_hit   = (idle_ld_pre & op_wraps_fast) | b0_ld_hit_q;
    wire b1_ld_hit   = ((st_b1a & ~b1a_ld_rep) | st_b1w) & ld_match;
    wire b0_st_hit   = (idle_st_pre & op_wraps_fast) | ((st_b0a | st_b0w) & st_match);
    wire b1_st_hit   = (st_b1a | st_b1w) & st_match;

    // Late-select on op_wraps_fast for beat0_data_d (<16 FO4!)
    wire [G6LCCfg.XLEN-1:0] b0_q_cand = (b0_ld_hit_q & ~ld_ex_fu_i.valid)
                                        ? G6LCCfg.XLEN'(b0_aligned_q) : beat0_data_q;
    wire [G6LCCfg.XLEN-1:0] b0_i_cand = (idle_ld_pre & ~ld_ex_fu_i.valid)
                                        ? G6LCCfg.XLEN'(b0_aligned_i) : b0_q_cand;
    assign beat0_data_d = op_wraps_fast ? b0_i_cand : b0_q_cand;

    wire hold_set = b1_ld_hit & ~ld_ex_fu_i.valid;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
    wire hold_emit     = hold_v_q;
    wire hold_wait_clr = 1'b0;
`else
    wire hold_emit     = hold_v_q & ~ld_valid_fu_i;
    wire hold_wait_clr = wait_miss & ld_match;
`endif
    assign hold_v_d   = ~flush_i & ~hold_wait_clr & (hold_emit ? 1'b0 : (hold_set | hold_v_q));
    assign hold_r_d   = hold_set ? b1_assembled      : hold_r_q;
    assign hold_op_d  = hold_set ? orig_q.operation  : hold_op_q;
    assign hold_tid_d = hold_set ? orig_q.trans_id   : hold_tid_q;

    assign ld_replay_o    = ~flush_i & st_idle & ~hold_v_q & split_fsm_rep;
    assign ld_replay_id_o = ctrl_i.trans_id;

    // Flop-only precomputed finish_load result (keeps FunctionTiming off hold_emit intoout!)
    logic [G6LCCfg.XLEN-1:0] hold_finished;
    always_comb begin : p_hold_finish
      unique case (hold_op_q)
        LB:      hold_finished = {{G6LCCfg.XLEN - 8{hold_r_q[7]}},   hold_r_q[7:0]};
        HLV_B:   hold_finished = {{G6LCCfg.XLEN - 8{hold_r_q[7]}},   hold_r_q[7:0]};
        LBU:     hold_finished = {{G6LCCfg.XLEN - 8{1'b0}},          hold_r_q[7:0]};
        HLV_BU:  hold_finished = {{G6LCCfg.XLEN - 8{1'b0}},          hold_r_q[7:0]};
        LH:      hold_finished = {{G6LCCfg.XLEN - 16{hold_r_q[15]}}, hold_r_q[15:0]};
        HLV_H:   hold_finished = {{G6LCCfg.XLEN - 16{hold_r_q[15]}}, hold_r_q[15:0]};
        FLH:     hold_finished = {{G6LCCfg.XLEN - 16{1'b1}},         hold_r_q[15:0]};
        LHU:     hold_finished = {{G6LCCfg.XLEN - 16{1'b0}},         hold_r_q[15:0]};
        HLV_HU:  hold_finished = {{G6LCCfg.XLEN - 16{1'b0}},         hold_r_q[15:0]};
        HLVX_HU: hold_finished = {{G6LCCfg.XLEN - 16{1'b0}},         hold_r_q[15:0]};
        LW:      hold_finished = {{G6LCCfg.XLEN - 32{hold_r_q[31]}}, hold_r_q[31:0]};
        HLV_W:   hold_finished = {{G6LCCfg.XLEN - 32{hold_r_q[31]}}, hold_r_q[31:0]};
        FLW:     hold_finished = {{G6LCCfg.XLEN - 32{1'b1}},         hold_r_q[31:0]};
        LWU:     hold_finished = {{G6LCCfg.XLEN - 32{1'b0}},         hold_r_q[31:0]};
        HLV_WU:  hold_finished = {{G6LCCfg.XLEN - 32{1'b0}},         hold_r_q[31:0]};
        HLVX_WU: hold_finished = {{G6LCCfg.XLEN - 32{1'b0}},         hold_r_q[31:0]};
        default: hold_finished = hold_r_q[G6LCCfg.XLEN-1:0];
      endcase
    end

    assign ld_result_o = hold_emit ? hold_finished : ld_result_fu_i;
    assign ld_tid_o    = hold_emit ? hold_tid_q    : ld_tid_fu_i;
    always_comb begin : p_ld_ex_out
      if (hold_emit) begin
        ld_ex_o = '0;
      end else begin
        ld_ex_o = ld_ex_fu_i;
`ifndef G6LC_MUT_ZICCLSM_B0_ALIGNED_TVAL
        if (b0_ld_hit && ld_ex_fu_i.valid && G6LCCfg.TvalEn)
          ld_ex_o.tval = st_idle ? G6LCCfg.XLEN'(ctrl_i.vaddr) : G6LCCfg.XLEN'(orig_q.vaddr);
`endif
      end
    end

    // Late-select ld_valid_o on op_wraps_fast (<16 FO4!)
    wire ld_vld_w0 = hold_emit ? 1'b1 :
                     (wait_miss & ld_match) ? 1'b0 :
                     (b0_ld_hit_q | b1_ld_hit) ? ld_ex_fu_i.valid :
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
                     ((st_b0a | st_b0w | st_b1a | st_b1w) ? 1'b0 : ld_valid_fu_i);
`else
                     ld_valid_fu_i;
`endif
    wire ld_vld_w1 = hold_emit ? 1'b1 :
                     (wait_miss & ld_match) ? 1'b0 :
                     (idle_ld_pre | b0_ld_hit_q | b1_ld_hit) ? ld_ex_fu_i.valid :
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
                     ((st_b0a | st_b0w | st_b1a | st_b1w) ? 1'b0 : ld_valid_fu_i);
`else
                     ld_valid_fu_i;
`endif
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
    assign ld_valid_o = wait_miss ? 1'b0 : (op_wraps_fast ? ld_vld_w1 : ld_vld_w0);
`else
    assign ld_valid_o = op_wraps_fast ? ld_vld_w1 : ld_vld_w0;
`endif

    // Store completion owner
    always_comb begin : p_st_out
      st_valid_o  = st_valid_fu_i;
      st_result_o = st_result_fu_i;
      st_ex_o     = st_ex_fu_i;
      st_tid_o    = st_tid_fu_i;

`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
      if (st_b0a || st_b0w || st_b1a || st_b1w) st_valid_o = 1'b0;
`endif
      if (b0_st_hit) begin
        st_valid_o = st_ex_fu_i.valid;
      end else if (b1_st_hit) begin
        st_valid_o  = 1'b1;
        st_result_o = orig_q.data;
        st_ex_o     = st_ex_fu_i;
        st_tid_o    = orig_q.trans_id;
      end

      if (wait_miss) begin
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
        st_valid_o = 1'b0;
`else
        if (st_match) st_valid_o = 1'b0;
`endif
      end
    end

    // Compact 2-hop state_d & pop_*_byp_o owner (<16 FO4!)
    wire idle_go_act = split_fsm_go;
    wire idle_ld_rep = idle_go_act & (ctrl_i.fu == LOAD) & lu_replay_fu_i;
    wire state_e idle_when_wrap =
        (ctrl_i.fu == STORE) ? (st_match_idle ? (st_ex_fu_i.valid ? IDLE : B1_ACTIVE)
                                              : (pop_st_fu_i ? B0_WAIT : B0_ACTIVE)) :
        lu_replay_fu_i       ? IDLE :
        ld_match_idle        ? (ld_ex_fu_i.valid ? IDLE : B1_ACTIVE) :
        pop_ld_fu_i          ? B0_WAIT : B0_ACTIVE;

    wire state_e b0a_ld_next = lu_replay_fu_i ? IDLE :
                               ld_match       ? (ld_ex_fu_i.valid ? IDLE : B1_ACTIVE) :
                               pop_ld_fu_i    ? B0_WAIT : B0_ACTIVE;
    wire state_e b0a_st_next = st_match       ? (st_ex_fu_i.valid ? IDLE : B1_ACTIVE) :
                               pop_st_fu_i    ? B0_WAIT : B0_ACTIVE;

    always_comb begin : p_fsm_state
      unique case (state_q)
        IDLE:      state_d = (split_base_ok & ~unchk_ld_blk & op_wraps_fast) ? idle_when_wrap : IDLE;
        B0_ACTIVE: state_d = is_load ? b0a_ld_next : b0a_st_next;
        B0_WAIT:   state_d = is_load ? (ld_match ? (ld_ex_fu_i.valid ? IDLE : B1_ACTIVE) : B0_WAIT)
                                     : (st_match ? (st_ex_fu_i.valid ? IDLE : B1_ACTIVE) : B0_WAIT);
        B1_ACTIVE: state_d = is_load ? ((lu_replay_fu_i | ld_match) ? IDLE : (pop_ld_fu_i ? B1_WAIT : B1_ACTIVE))
                                     : (st_match ? IDLE : (pop_st_fu_i ? B1_WAIT : B1_ACTIVE));
        B1_WAIT:   state_d = (st_match | ld_match) ? IDLE : B1_WAIT;
        default:   state_d = IDLE;
      endcase
      if (flush_i || wait_miss) state_d = IDLE;
    end

    wire idle_pop_ld_wrap = unchk_ld_blk ? (ctrl_i.fu == LOAD)
                                         : (((ctrl_i.fu == LOAD) & lu_replay_fu_i) |
                                            (ld_match_idle & ld_ex_fu_i.valid));
    wire idle_pop_st_wrap = unchk_ld_blk ? (ctrl_i.fu == STORE)
                                         : (st_match_idle & st_ex_fu_i.valid);
    wire non_idle_pop_ld = st_b0a ? (b0a_ld_rep | (ld_match & ld_ex_fu_i.valid)) :
                           st_b0w ? (ld_match & ld_ex_fu_i.valid) :
                           st_b1a ? (b1a_ld_rep | ld_match) :
                           st_b1w ? ld_match : pop_ld_fu_i;
    wire non_idle_pop_st = (st_b0a | st_b0w) ? (st_match & st_ex_fu_i.valid) :
                           (st_b1a | st_b1w) ? st_match : pop_st_fu_i;

    assign pop_ld_byp_o = flush_i ? 1'b0 :
                          wait_miss ? is_load :
                          st_idle ? (~hold_v_q & ((split_base_ok & op_wraps_fast) ? idle_pop_ld_wrap : pop_ld_fu_i)) :
                                    non_idle_pop_ld;
    assign pop_st_byp_o = flush_i ? 1'b0 :
                          wait_miss ? ~is_load :
                          st_idle ? (~hold_v_q & ((split_base_ok & op_wraps_fast) ? idle_pop_st_wrap : pop_st_fu_i)) :
                                    non_idle_pop_st;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q      <= IDLE;
        orig_q       <= '0;
        beat0_data_q <= '0;
        off_q        <= '0;
        n0_q         <= '0;
        n1_q         <= '0;
        hold_v_q     <= 1'b0;
        hold_r_q     <= '0;
        hold_op_q    <= LD;
        hold_tid_q   <= '0;
      end else begin
        state_q      <= state_d;
        orig_q       <= orig_d;
        beat0_data_q <= beat0_data_d;
        off_q        <= off_d;
        n0_q         <= n0_d;
        n1_q         <= n1_d;
        hold_v_q     <= hold_v_d;
        hold_r_q     <= hold_r_d;
        hold_op_q    <= hold_op_d;
        hold_tid_q   <= hold_tid_d;
      end
    end
  end
endmodule
