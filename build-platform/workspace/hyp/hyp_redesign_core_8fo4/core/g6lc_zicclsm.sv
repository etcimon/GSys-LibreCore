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
      2'b10:   wraps = (unsigned'(off) > unsigned'(W - 4));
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
    assign wrap_sz2 = (unsigned'(off) > unsigned'(W - 4));
    assign wrap_sz3 = (off != 3'b000);
    assign fu_ls    = (ctrl_i.fu == LOAD) || (ctrl_i.fu == STORE);
    always_comb begin : p_op_wraps
      unique case (ctrl_i.operation)
        LB, LBU, HLV_B, HLV_BU, SB, HSV_B, FLB, FSB,
        CBO_CLEAN, CBO_FLUSH, CBO_INVAL, CBO_ZERO, CBO_NONE,
        AMO_LRW, AMO_LRD, AMO_SCW, AMO_SCD,
        AMO_SWAPW, AMO_ADDW, AMO_ANDW, AMO_ORW, AMO_XORW,
        AMO_MAXW, AMO_MAXWU, AMO_MINW, AMO_MINWU,
        AMO_SWAPD, AMO_ADDD, AMO_ANDD, AMO_ORD, AMO_XORD,
        AMO_MAXD, AMO_MAXDU, AMO_MIND, AMO_MINDU,
        AMO_CASW, AMO_CASD, AMO_CASQ: op_wraps_fast = 1'b0;
        LH, LHU, HLV_H, HLV_HU, HLVX_HU, SH, HSV_H, FLH, FSH: op_wraps_fast = wrap_sz1;
        LW, LWU, HLV_W, HLV_WU, HLVX_WU, SW, HSV_W, FLW, FSW: op_wraps_fast = wrap_sz2;
        default: op_wraps_fast = wrap_sz3;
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

    // A136 + A10: byte-granular 8:1 muxes replace three 64-bit dynamic shifts
    // and 64-bit mask subtractors. Beat-0 data is right-aligned by off_q at
    // capture (1+ cycle early), and beat-1 assembly selects per byte lane.
    assign b0_in64 = 64'(ld_result_fu_i);
    logic [63:0] b0_q64, orig_data64;
    assign b0_q64      = 64'(beat0_data_q);
    assign orig_data64 = 64'(orig_q.data);
    for (genvar b = 0; b < 8; b++) begin : gen_byte_mux
      logic [2:0] b0_src, b1_src, st_src;
      assign b0_src = 3'(b) + off_eff;
      assign b0_aligned[b*8 +: 8] = b0_in64[b0_src*8 +: 8];
      assign b1_src = 3'(b) - n0_q[2:0];
      assign b1_assembled[b*8 +: 8] = (4'(b) < n0_q)
          ? b0_q64[b*8 +: 8]
          : b0_in64[b1_src*8 +: 8];
      assign st_src = 3'(b) + n0_q[2:0];
      assign st_b1_data[b*8 +: 8] = ((4'(b) + n0_q) < 4'd8)
          ? orig_data64[st_src*8 +: 8]
          : 8'h00;
    end

    always_comb begin
      beat0 = orig_q;
      beat1 = orig_q;
      if (orig_q.fu == LOAD) begin
        beat0.vaddr = {orig_q.vaddr[G6LCCfg.VLEN-1:3], 3'b000};
        beat0.operation = G6LCCfg.IS_XLEN64 ? LD : LWU;
        beat0.be = '1;
        beat1.vaddr = beat0.vaddr + G6LCCfg.VLEN'(W);
        beat1.operation = beat0.operation;
        beat1.be = '1;
      end else begin
        beat0.be = ((8'((8'b1 << n0_q) - 1)) << orig_q.vaddr[2:0]);
        beat1.vaddr = orig_q.vaddr + G6LCCfg.VLEN'(n0_q);
        beat1.data = G6LCCfg.XLEN'(st_b1_data);
        beat1.be = 8'((8'b1 << n1_q) - 1);
      end
      beat0.valid = 1'b1;
      beat1.valid = 1'b1;
      beat0.is_speculative_load_miss = orig_q.is_speculative_load_miss | ctrl_i.is_speculative_load_miss;
      beat1.is_speculative_load_miss = orig_q.is_speculative_load_miss | ctrl_i.is_speculative_load_miss;
    end

    // Separate `split_orig`, `split_ctrl`, and `split_fsm` strobes isolate the
    // ~160-bit `orig_d` and ~160-bit `ctrl_o` mux loads from the FSM/completion cone.
    logic split_orig_go, split_ctrl_go, split_ctrl_rep, split_fsm_go, split_fsm_rep;
`ifndef G6LC_MUT_ZICCLSM_UNCHECKED_SPLIT
    wire unchk_ld_blk = G6LCCfg.OoOEn && fu_ls && !ld_head_checked_i;
`else
    wire unchk_ld_blk = 1'b0;
`endif
    assign split_orig_go  = (state_q == IDLE) && !hold_v_q && !unchk_ld_blk &&
                            ctrl_i.valid && fu_ls && !ctrl_i.is_speculative_load_miss && op_wraps_fast;
    assign split_ctrl_go  = (state_q == IDLE) && !hold_v_q && !unchk_ld_blk &&
                            ctrl_i.valid && fu_ls && !ctrl_i.is_speculative_load_miss && op_wraps_fast;
    assign split_ctrl_rep = (state_q == IDLE) && !hold_v_q &&  unchk_ld_blk &&
                            ctrl_i.valid && fu_ls && !ctrl_i.is_speculative_load_miss && op_wraps_fast;
    assign split_fsm_go   = (state_q == IDLE) && !hold_v_q && !unchk_ld_blk && split_now;
    assign split_fsm_rep  = (state_q == IDLE) && !hold_v_q &&  unchk_ld_blk && split_now;

    assign orig_d = split_orig_go ? ctrl_i : orig_q;
    assign off_d  = split_orig_go ? off    : off_q;
    assign n0_d   = split_orig_go ? n0     : n0_q;
    assign n1_d   = split_orig_go ? n1     : n1_q;

    always_comb begin : p_ctrl_out
      ctrl_o = ctrl_i;
      unique case (state_q)
        IDLE: begin
          if (hold_v_q || split_ctrl_rep) begin
            ctrl_o.valid = 1'b0;
          end else if (split_ctrl_go) begin
            if (ctrl_i.fu == LOAD) begin
              ctrl_o.vaddr     = {ctrl_i.vaddr[G6LCCfg.VLEN-1:3], 3'b000};
              ctrl_o.operation = G6LCCfg.IS_XLEN64 ? LD : LWU;
              ctrl_o.be        = '1;
            end else begin
              ctrl_o.be = ((8'((8'b1 << n0) - 1)) << off);
            end
          end
        end
        B0_ACTIVE: ctrl_o = beat0;
        B0_WAIT: begin
          ctrl_o       = orig_q;
          ctrl_o.valid = 1'b0;
        end
        B1_ACTIVE: ctrl_o = beat1;
        B1_WAIT: begin
          ctrl_o       = orig_q;
          ctrl_o.valid = 1'b0;
        end
        default: ;
      endcase
      if (((state_q == B0_WAIT) || (state_q == B1_WAIT)) &&
          ctrl_i.is_speculative_load_miss) begin
        ctrl_o.valid = 1'b0;
      end
      if (flush_i) begin
        ctrl_o.valid = 1'b0;
      end
    end

    always_comb begin
      state_d        = state_q;
      beat0_data_d   = beat0_data_q;
      hold_v_d       = hold_v_q;
      hold_r_d       = hold_r_q;
      hold_op_d      = hold_op_q;
      hold_tid_d     = hold_tid_q;
      pop_ld_byp_o   = pop_ld_fu_i;
      pop_st_byp_o   = pop_st_fu_i;
      ld_valid_o     = ld_valid_fu_i;
      ld_result_o    = ld_result_fu_i;
      ld_ex_o        = ld_ex_fu_i;
      ld_tid_o       = ld_tid_fu_i;
      st_valid_o     = st_valid_fu_i;
      st_result_o    = st_result_fu_i;
      st_ex_o        = st_ex_fu_i;
      st_tid_o       = st_tid_fu_i;
      ld_replay_o    = 1'b0;
      ld_replay_id_o = ctrl_i.trans_id;

      unique case (state_q)
        IDLE: begin
          if (hold_v_q) begin
            pop_ld_byp_o = 1'b0;
            pop_st_byp_o = 1'b0;
          end else if (split_fsm_rep) begin
            state_d        = IDLE;
            pop_ld_byp_o   = (ctrl_i.fu == LOAD);
            pop_st_byp_o   = (ctrl_i.fu == STORE);
            ld_replay_o    = 1'b1;
            ld_replay_id_o = ctrl_i.trans_id;
          end else if (split_fsm_go) begin
            state_d      = B0_ACTIVE;
            pop_ld_byp_o = 1'b0;
            pop_st_byp_o = 1'b0;
            if (ctrl_i.fu == LOAD && lu_replay_fu_i) begin
              state_d      = IDLE;
              pop_ld_byp_o = 1'b1;
            end else if (ld_match_idle) begin
              if (ld_ex_fu_i.valid) begin
                ld_valid_o   = 1'b1;
`ifndef G6LC_MUT_ZICCLSM_B0_ALIGNED_TVAL
                if (G6LCCfg.TvalEn) ld_ex_o.tval = G6LCCfg.XLEN'(ctrl_i.vaddr);
`endif
                pop_ld_byp_o = 1'b1;
                state_d      = IDLE;
              end else begin
                ld_valid_o   = 1'b0;
                beat0_data_d = G6LCCfg.XLEN'(b0_aligned);
                state_d      = B1_ACTIVE;
              end
            end else if (ctrl_i.fu == LOAD && pop_ld_fu_i) state_d = B0_WAIT;
            if (st_match_idle) begin
              if (st_ex_fu_i.valid) begin
                st_valid_o   = 1'b1;
                pop_st_byp_o = 1'b1;
                state_d      = IDLE;
              end else begin
                st_valid_o   = 1'b0;
                state_d      = B1_ACTIVE;
              end
            end else if (ctrl_i.fu == STORE && pop_st_fu_i) state_d = B0_WAIT;
          end
        end
        B0_ACTIVE: begin
          pop_ld_byp_o = 1'b0;
          pop_st_byp_o = 1'b0;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
          ld_valid_o   = 1'b0;
          st_valid_o   = 1'b0;
`endif
          if (is_load && lu_replay_fu_i) begin
            state_d      = IDLE;
            pop_ld_byp_o = 1'b1;
          end else if (ld_match) begin
            if (ld_ex_fu_i.valid) begin
              ld_valid_o   = 1'b1;
`ifndef G6LC_MUT_ZICCLSM_B0_ALIGNED_TVAL
              if (G6LCCfg.TvalEn) ld_ex_o.tval = G6LCCfg.XLEN'(orig_q.vaddr);
`endif
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              ld_valid_o   = 1'b0;
              beat0_data_d = G6LCCfg.XLEN'(b0_aligned);
              state_d      = B1_ACTIVE;
            end
          end else if (is_load && pop_ld_fu_i) state_d = B0_WAIT;
          if (st_match) begin
            if (st_ex_fu_i.valid) begin
              st_valid_o   = 1'b1;
              pop_st_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              st_valid_o   = 1'b0;
              state_d      = B1_ACTIVE;
            end
          end else if (!is_load && pop_st_fu_i) state_d = B0_WAIT;
        end
        B0_WAIT: begin
          pop_ld_byp_o = 1'b0;
          pop_st_byp_o = 1'b0;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
          ld_valid_o   = 1'b0;
          st_valid_o   = 1'b0;
`endif
          if (ld_match) begin
            if (ld_ex_fu_i.valid) begin
              ld_valid_o   = 1'b1;
`ifndef G6LC_MUT_ZICCLSM_B0_ALIGNED_TVAL
              if (G6LCCfg.TvalEn) ld_ex_o.tval = G6LCCfg.XLEN'(orig_q.vaddr);
`endif
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              ld_valid_o   = 1'b0;
              beat0_data_d = G6LCCfg.XLEN'(b0_aligned);
              state_d      = B1_ACTIVE;
            end
          end
          if (st_match) begin
            if (st_ex_fu_i.valid) begin
              st_valid_o   = 1'b1;
              pop_st_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              st_valid_o   = 1'b0;
              state_d      = B1_ACTIVE;
            end
          end
        end
        B1_ACTIVE: begin
          pop_ld_byp_o   = 1'b0;
          pop_st_byp_o   = 1'b0;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
          ld_valid_o     = 1'b0;
          st_valid_o     = 1'b0;
`endif
          if (is_load && lu_replay_fu_i) begin
            state_d      = IDLE;
            pop_ld_byp_o = 1'b1;
          end else if (ld_match) begin
            if (ld_ex_fu_i.valid) begin
              ld_valid_o   = 1'b1;
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              ld_valid_o   = 1'b0;
              hold_v_d     = 1'b1;
              hold_r_d     = b1_assembled;
              hold_op_d    = orig_q.operation;
              hold_tid_d   = orig_q.trans_id;
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end
          end else if (is_load && pop_ld_fu_i) state_d = B1_WAIT;
          if (st_match) begin
            st_valid_o   = 1'b1;
            st_result_o  = orig_q.data;
            st_ex_o      = st_ex_fu_i;
            st_tid_o     = orig_q.trans_id;
            pop_st_byp_o = 1'b1;
            state_d      = IDLE;
          end else if (!is_load && pop_st_fu_i) state_d = B1_WAIT;
        end
        B1_WAIT: begin
          pop_ld_byp_o = 1'b0;
          pop_st_byp_o = 1'b0;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
          ld_valid_o   = 1'b0;
          st_valid_o   = 1'b0;
`endif
          if (ld_match) begin
            if (ld_ex_fu_i.valid) begin
              ld_valid_o   = 1'b1;
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end else begin
              ld_valid_o   = 1'b0;
              hold_v_d     = 1'b1;
              hold_r_d     = b1_assembled;
              hold_op_d    = orig_q.operation;
              hold_tid_d   = orig_q.trans_id;
              pop_ld_byp_o = 1'b1;
              state_d      = IDLE;
            end
          end
          if (st_match) begin
            st_valid_o   = 1'b1;
            st_result_o  = orig_q.data;
            st_ex_o      = st_ex_fu_i;
            st_tid_o     = orig_q.trans_id;
            pop_st_byp_o = 1'b1;
            state_d      = IDLE;
          end
        end
        default: state_d = IDLE;
      endcase

      if (hold_v_q) begin
`ifndef G6LC_MUT_ZICCLSM_TID_SWALLOW
        if (!ld_valid_fu_i) begin
`endif
          ld_valid_o  = 1'b1;
          ld_result_o = finish_load(hold_op_q, hold_r_q);
          ld_tid_o    = hold_tid_q;
          ld_ex_o     = '0;
          hold_v_d    = 1'b0;
`ifndef G6LC_MUT_ZICCLSM_TID_SWALLOW
        end
`endif
      end

      // OoO wrong-path recovery for an in-flight split: a cancelled_mask
      // squash does not raise flush_i, so the held op's beats never produce
      // the awaited result and the WAIT arms would pin the bypass head
      // forever (the load/store unit drops the beat on the same mask). In
      // the WAIT arms every issued beat has already popped (the ACTIVE->WAIT
      // edge consumed its pop_ld/st_fu_i), so no beat completion is still
      // outstanding: releasing the head here cannot double-pop. ctrl_i is
      // still the held op (pop_*_byp_o is 0 while split), so its
      // is_speculative_load_miss tracks orig_q.trans_id's cancel.
      if (((state_q == B0_WAIT) || (state_q == B1_WAIT)) &&
          ctrl_i.is_speculative_load_miss) begin
        state_d        = IDLE;
`ifdef G6LC_MUT_ZICCLSM_TID_SWALLOW
        ld_valid_o     = 1'b0;
        st_valid_o     = 1'b0;
`else
        if (ld_match) begin
          ld_valid_o   = 1'b0;
          hold_v_d     = 1'b0;
        end
        if (st_match) st_valid_o = 1'b0;
`endif
        pop_ld_byp_o   = is_load;
        pop_st_byp_o   = !is_load;
      end

      if (flush_i) begin
        state_d      = IDLE;
        hold_v_d     = 1'b0;
        ctrl_o.valid = 1'b0;
        // Do not mask ld_valid_o/st_valid_o here. They are completion facts
        // for entries already presented to the scoreboard; the exception or
        // commit event they expose can itself be the same-cycle flush cause.
        // Masking them closes a zero-delay controller/writeback loop. Dead
        // speculative state is still killed through ctrl_o.valid, the pop
        // strobes, replay, hold_v_d and the pipeline/queue flush edges.
        pop_ld_byp_o = 1'b0;
        pop_st_byp_o = 1'b0;
        ld_replay_o  = 1'b0;
      end
    end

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
