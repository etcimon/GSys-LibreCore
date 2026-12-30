// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Rohan Arshid, 10xEngineers
// Date: 22.01.2024
// Description: Contains the logic for decoding cm.push, cm.pop, cm.popret, 
//              cm.popretz, cm.mvsa01, and cm.mva01s instructions of the 
//              Zcmp Extension

module macro_decoder #(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
    input  logic [31:0] instr_i,
    input  logic        clk_i,                      // Clock
    input  logic        rst_ni,                     // Synchronous reset
    input  logic        is_macro_instr_i,           // Instruction is of macro extension
    input  logic        illegal_instr_i,            // From compressed decoder
    input  logic        is_compressed_i,
    input  logic        issue_ack_i,                // Check if the instruction is acknowledged
    output logic [31:0] instr_o,
    output logic        illegal_instr_o,
    output logic        is_compressed_o,
    output logic        fetch_stall_o,              // Wait while push/pop/move instructions expand
    output logic        is_last_macro_instr_o,
    output logic        is_double_rd_macro_instr_o
);

  // FSM States
  enum logic [2:0] {
    IDLE,
    INIT,
    PUSH_ADDI,
    POPRETZ_1,
    MOVE,
    PUSH_POP_INSTR_2
  }
      state_d, state_q;

  // Instruction Types
  enum logic [2:0] {
    PUSH,
    POP,
    POPRETZ,
    POPRET,
    MVA01S,
    MVSA01
  } macro_instr_type;

  // Temporary registers
  logic [3:0] reg_numbers, reg_numbers_q, reg_numbers_d;
  logic [11:0] stack_adj;
  logic [4:0] xreg1, xreg2, store_reg, store_reg_q, store_reg_d;
  logic [1:0] popretz_inst_q, popretz_inst_d;
  logic [11:0] offset_reg, offset_q, offset_d;
  logic [31:0] instr_o_reg;

  riscv::itype_t itype_inst;
  assign instr_o = instr_o_reg;
  assign is_compressed_o = is_macro_instr_i ? 1'b1 : is_compressed_i;

  // Parallel instruction-field decodes directly off instr_i (H-PT1 / H-RL1:
  // eliminates serializing decode + stack_adj + negate + FSM + 32b instr_o).
  logic dec_type_illegal;
  always_comb begin : p_dec_type
    macro_instr_type = PUSH;
    dec_type_illegal = 1'b0;
    unique case (instr_i[12:10])
      3'b110: begin
        unique case (instr_i[9:8])
          2'b00:   macro_instr_type = PUSH;
          2'b10:   macro_instr_type = POP;
          default: dec_type_illegal = 1'b1;
        endcase
      end
      3'b111: begin
        unique case (instr_i[9:8])
          2'b00:   macro_instr_type = POPRETZ;
          2'b10:   macro_instr_type = POPRET;
          default: dec_type_illegal = 1'b1;
        endcase
      end
      3'b011: begin
        unique case (instr_i[6:5])
          2'b01:   macro_instr_type = MVSA01;
          2'b11:   macro_instr_type = MVA01S;
          default: dec_type_illegal = 1'b1;
        endcase
      end
      default: dec_type_illegal = 1'b1;
    endcase
  end

  wire is_mv_type    = !dec_type_illegal && ((macro_instr_type == MVSA01) || (macro_instr_type == MVA01S));
  wire is_push_type  = !dec_type_illegal && (macro_instr_type == PUSH);
  wire is_pop_any    = !dec_type_illegal &&
                       ((macro_instr_type == POP) || (macro_instr_type == POPRETZ) || (macro_instr_type == POPRET));
  wire mv_same_reg   = (instr_i[9:7] == instr_i[4:2]);
  wire dec_illegal   = is_macro_instr_i && (dec_type_illegal || (is_mv_type && mv_same_reg));

  assign xreg1 = (is_macro_instr_i && is_mv_type && !mv_same_reg)
                 ? {instr_i[9:8] > 2'd0, instr_i[9:8] == 2'd0, instr_i[9:7]} : 5'h0;
  assign xreg2 = (is_macro_instr_i && is_mv_type && !mv_same_reg)
                 ? {instr_i[4:3] > 2'd0, instr_i[4:3] == 2'd0, instr_i[4:2]} : 5'h0;

  // Constant LUTs for reg_numbers, reg_numbers-1, store_reg, store_reg_d, stack_adj,
  // -stack_adj (push_imm), stack_adj-4 (pop_imm), pop_imm-4, and pop_imm+FFC!
  logic [3:0] reg_num_m1_lut;
  logic [4:0] init_store_reg_lut, init_store_reg_d_lut;
  always_comb begin : p_rlist_lut
    unique case (instr_i[7:4])
      4'h4: begin reg_numbers = 4'd1;  reg_num_m1_lut = 4'd0;  init_store_reg_lut = 5'd15; init_store_reg_d_lut = 5'd14; end
      4'h5: begin reg_numbers = 4'd2;  reg_num_m1_lut = 4'd1;  init_store_reg_lut = 5'd16; init_store_reg_d_lut = 5'd15; end
      4'h6: begin reg_numbers = 4'd3;  reg_num_m1_lut = 4'd2;  init_store_reg_lut = 5'd17; init_store_reg_d_lut = 5'd16; end
      4'h7: begin reg_numbers = 4'd4;  reg_num_m1_lut = 4'd3;  init_store_reg_lut = 5'd18; init_store_reg_d_lut = 5'd17; end
      4'h8: begin reg_numbers = 4'd5;  reg_num_m1_lut = 4'd4;  init_store_reg_lut = 5'd19; init_store_reg_d_lut = 5'd18; end
      4'h9: begin reg_numbers = 4'd6;  reg_num_m1_lut = 4'd5;  init_store_reg_lut = 5'd20; init_store_reg_d_lut = 5'd19; end
      4'hA: begin reg_numbers = 4'd7;  reg_num_m1_lut = 4'd6;  init_store_reg_lut = 5'd21; init_store_reg_d_lut = 5'd20; end
      4'hB: begin reg_numbers = 4'd8;  reg_num_m1_lut = 4'd7;  init_store_reg_lut = 5'd22; init_store_reg_d_lut = 5'd21; end
      4'hC: begin reg_numbers = 4'd9;  reg_num_m1_lut = 4'd8;  init_store_reg_lut = 5'd23; init_store_reg_d_lut = 5'd22; end
      4'hD: begin reg_numbers = 4'd10; reg_num_m1_lut = 4'd9;  init_store_reg_lut = 5'd24; init_store_reg_d_lut = 5'd23; end
      4'hE: begin reg_numbers = 4'd11; reg_num_m1_lut = 4'd10; init_store_reg_lut = 5'd25; init_store_reg_d_lut = 5'd24; end
      4'hF: begin reg_numbers = 4'd12; reg_num_m1_lut = 4'd11; init_store_reg_lut = 5'd27; init_store_reg_d_lut = 5'd26; end
      default: begin reg_numbers = 4'd0; reg_num_m1_lut = 4'hF; init_store_reg_lut = 5'd14; init_store_reg_d_lut = 5'd13; end
    endcase
  end
  assign store_reg = is_macro_instr_i ? init_store_reg_lut : 5'h0;

  // stack_adj is a multiple of 16: `base_16 + (instr_i[3:2] + 1) * 16` when rlist >= 4.
  logic [3:0] base_chunks;
  always_comb begin : p_stack_base
    base_chunks = 4'd0;
    if (G6LCCfg.IS_XLEN32) begin
      unique case (instr_i[7:4])
        4'h4, 4'h5, 4'h6, 4'h7: base_chunks = 4'd1;
        4'h8, 4'h9, 4'hA, 4'hB: base_chunks = 4'd2;
        4'hC, 4'hD, 4'hE:       base_chunks = 4'd3;
        4'hF:                   base_chunks = 4'd4;
        default:                base_chunks = 4'd0;
      endcase
    end else begin
      unique case (instr_i[7:4])
        4'h4, 4'h5: base_chunks = 4'd1;
        4'h6, 4'h7: base_chunks = 4'd2;
        4'h8, 4'h9: base_chunks = 4'd3;
        4'hA, 4'hB: base_chunks = 4'd4;
        4'hC, 4'hD: base_chunks = 4'd5;
        4'hE:       base_chunks = 4'd6;
        4'hF:       base_chunks = 4'd7;
        default:    base_chunks = 4'd0;
      endcase
    end
  end
  wire [3:0] total_chunks = (base_chunks == 4'd0) ? 4'd0 : (base_chunks + {2'b00, instr_i[3:2]});
  assign stack_adj = is_macro_instr_i ? {4'b0, total_chunks, 4'b0} : 12'h0;

  // Separate 12-bit continuous wires avoid 60-bit bundle fanout on tc_zero (A146).
  wire        tc_zero = !is_macro_instr_i || (total_chunks == 4'd0);
  wire [3:0]  tc_neg  = (~total_chunks) + 4'd1;
  wire [3:0]  tc_inv  = ~total_chunks;
  wire [3:0]  tc_m1   = total_chunks - 4'd1;

  wire [11:0] push_imm_c    = tc_zero ? 12'h000 : {4'hF, tc_neg, 4'h0};
  wire [11:0] push_imm_m4_c = tc_zero ? 12'hFFC : {4'hF, tc_inv, 4'hC};
  wire [11:0] pop_imm_c     = tc_zero ? 12'hFFC : {4'h0, tc_m1,  4'hC};
  wire [11:0] pop_imm_m4_c  = tc_zero ? 12'hFF8 : {4'h0, tc_m1,  4'h8};

  assign itype_inst.imm    = is_push_type ? push_imm_c : pop_imm_c;
  assign itype_inst.rs1    = '0;
  assign itype_inst.funct3 = '0;
  assign itype_inst.rd     = '0;
  assign itype_inst.opcode = '0;
  assign offset_reg        = pop_imm_c;

  // Precompute flopped counter/offset steps directly off registers (SelectIncrement A80).
  wire [11:0] offset_q_m4  = offset_q + 12'hFFC;
  wire [3:0]  reg_num_q_m1 = reg_numbers_q - 4'd1;
  wire [4:0]  store_q_m1   = store_reg_q - 5'd1;
  wire [1:0]  popretz_q_m1 = popretz_inst_q - 2'd1;

  wire init_push_ack  = (state_q == INIT) && issue_ack_i && is_macro_instr_i && is_push_type;
  wire init_pop_ack   = (state_q == INIT) && issue_ack_i && is_macro_instr_i && is_pop_any;
  wire init_step_cnt  = (init_push_ack || init_pop_ack) &&
                        ((reg_numbers_q >= 4'd2) && (reg_numbers_q <= 4'd12));
  wire init_step_sreg = (init_push_ack || init_pop_ack) &&
                        ((reg_numbers_q >= 4'd4) && (reg_numbers_q <= 4'd12));
  wire pp2_step       = (state_q == PUSH_POP_INSTR_2) && issue_ack_i && (is_push_type || is_pop_any);

  assign reg_numbers_d = ((state_q == IDLE) && is_macro_instr_i) ? reg_num_m1_lut :
                         init_step_cnt                           ? reg_num_q_m1   : reg_numbers_q;

  assign store_reg_d   = ((state_q == IDLE) && is_macro_instr_i) ? init_store_reg_d_lut :
                         (init_step_sreg || pp2_step)            ? store_q_m1           : store_reg_q;

  wire off_sel_push_idle = (state_q == IDLE) && is_macro_instr_i && is_push_type;
  wire off_sel_pop_idle  = (state_q == IDLE) && is_macro_instr_i && !is_push_type && is_pop_any;
  wire off_sel_step      = !(state_q == IDLE && is_macro_instr_i) && (init_step_cnt || pp2_step);
  for (genvar gs = 0; gs < 2; gs++) begin : gen_offset_slices
    localparam int unsigned LO = gs * 6;
    localparam int unsigned HI = LO + 5;
    localparam logic [5:0] FF8_SLICE = (gs == 0) ? 6'h38 : 6'h3F;
    logic sp_b, spo_b, st_b;
    assign sp_b  = off_sel_push_idle;
    assign spo_b = off_sel_pop_idle;
    assign st_b  = off_sel_step;
    assign offset_d[HI:LO] = sp_b  ? FF8_SLICE :
                             spo_b ? pop_imm_m4_c[HI:LO] :
                             st_b  ? offset_q_m4[HI:LO] :
                                     offset_q[HI:LO];
  end

  always_comb begin : p_popretz_next
    popretz_inst_d = popretz_inst_q;
    if ((state_q == IDLE) && is_macro_instr_i && is_pop_any) begin
      if (macro_instr_type == POPRETZ)     popretz_inst_d = 2'b11;
      else if (macro_instr_type == POPRET) popretz_inst_d = 2'b01;
      else                                 popretz_inst_d = 2'b00;
    end else if ((state_q == POPRETZ_1) && issue_ack_i &&
                 (popretz_inst_q inside {2'b11, 2'b10, 2'b01})) begin
      popretz_inst_d = popretz_q_m1;
    end
  end

  // Narrow FSM & scalar control flags
  always_comb begin : p_macro_fsm
    state_d                    = state_q;
    fetch_stall_o              = 1'b0;
    is_last_macro_instr_o      = 1'b0;
    is_double_rd_macro_instr_o = 1'b0;
    illegal_instr_o            = is_macro_instr_i ? dec_illegal : illegal_instr_i;

    unique case (state_q)
      IDLE: begin
        if (is_macro_instr_i) begin
          state_d = issue_ack_i ? INIT : IDLE;
          if (is_mv_type) begin
            fetch_stall_o              = 1'b1;
            is_double_rd_macro_instr_o = 1'b1;
            state_d                    = MOVE;
          end else if (is_push_type) begin
            fetch_stall_o = 1'b1;
            if (reg_numbers == 4'd1)       state_d = PUSH_ADDI;
            else if (reg_numbers == 4'd12) state_d = PUSH_POP_INSTR_2;
          end else if (is_pop_any) begin
            fetch_stall_o = 1'b1;
            if (reg_numbers == 4'd1) begin
              state_d = (macro_instr_type == POPRETZ) ? POPRETZ_1 : PUSH_ADDI;
            end else if (reg_numbers == 4'd12) begin
              state_d = PUSH_POP_INSTR_2;
            end
          end
        end
      end

      INIT: begin
        fetch_stall_o = is_macro_instr_i;
        if (init_push_ack) begin
          if (reg_numbers_q == 4'd1)       state_d = PUSH_ADDI;
          else if (reg_numbers_q == 4'd12) state_d = PUSH_POP_INSTR_2;
        end else if (init_pop_ack) begin
          if (reg_numbers_q == 4'd1) begin
            state_d = (macro_instr_type == POPRETZ) ? POPRETZ_1 : PUSH_ADDI;
          end else if (reg_numbers_q == 4'd12) begin
            state_d = PUSH_POP_INSTR_2;
          end
        end
      end

      MOVE: begin
        if (is_mv_type) begin
          if (issue_ack_i) begin
            fetch_stall_o              = 1'b0;
            is_last_macro_instr_o      = 1'b1;
            is_double_rd_macro_instr_o = 1'b1;
            state_d                    = IDLE;
          end
        end else begin
          illegal_instr_o = 1'b1;
        end
      end

      PUSH_ADDI: begin
        if (issue_ack_i && is_macro_instr_i &&
            ((macro_instr_type == POPRETZ) || (macro_instr_type == POPRET))) begin
          state_d       = POPRETZ_1;
          fetch_stall_o = 1'b1;
        end else if (issue_ack_i) begin
          state_d               = IDLE;
          fetch_stall_o         = 1'b0;
          is_last_macro_instr_o = 1'b1;
        end else begin
          fetch_stall_o = 1'b1;
        end
      end

      PUSH_POP_INSTR_2: begin
        fetch_stall_o = 1'b1;
        if (is_push_type || is_pop_any) begin
          if (issue_ack_i) state_d = INIT;
        end else begin
          illegal_instr_o = 1'b1;
        end
      end

      POPRETZ_1: begin
        unique case (popretz_inst_q)
          2'b11: fetch_stall_o = 1'b1;
          2'b10: begin
            fetch_stall_o = 1'b1;
            if (issue_ack_i) state_d = PUSH_ADDI;
          end
          2'b01: begin
            if (issue_ack_i) begin
              state_d               = IDLE;
              fetch_stall_o         = 1'b0;
              is_last_macro_instr_o = 1'b1;
            end
          end
          default: illegal_instr_o = 1'b1;
        endcase
      end

      default: state_d = IDLE;
    endcase
  end

  // Isolated 32-bit expanded instruction assembly (uses flopped offset_q / LUTs).
  wire [4:0] idle_rlist_reg = (reg_numbers == 4'd1) ? 5'h1 :
                              (reg_numbers == 4'd2) ? 5'h8 :
                              (reg_numbers == 4'd3) ? 5'h9 : store_reg;
  wire [4:0] init_rlist_reg = (reg_numbers_q == 4'd1) ? 5'h1 :
                              (reg_numbers_q == 4'd2) ? 5'h8 :
                              (reg_numbers_q == 4'd3) ? 5'h9 : store_reg_q;

  always_comb begin : p_instr_emit
    instr_o_reg = instr_i;
    unique case (state_q)
      IDLE: begin
        if (is_macro_instr_i && !dec_illegal) begin
          if (macro_instr_type == MVSA01) begin
            instr_o_reg = {12'h0, 5'hA, 3'h0, xreg1, riscv::OpcodeOpImm};
          end else if (macro_instr_type == MVA01S) begin
            instr_o_reg = {12'h0, xreg1, 3'h0, 5'hA, riscv::OpcodeOpImm};
          end else if (is_push_type && (reg_numbers >= 4'd1) && (reg_numbers <= 4'd12)) begin
            instr_o_reg = G6LCCfg.IS_XLEN64
                ? {7'b1111111, idle_rlist_reg, 5'h2, 3'h3, 5'b11000, riscv::OpcodeStore}
                : {7'b1111111, idle_rlist_reg, 5'h2, 3'h2, 5'b11100, riscv::OpcodeStore};
          end else if (is_pop_any && (reg_numbers >= 4'd1) && (reg_numbers <= 4'd12)) begin
            instr_o_reg = G6LCCfg.IS_XLEN64
                ? {pop_imm_m4_c, 5'h2, 3'h3, idle_rlist_reg, riscv::OpcodeLoad}
                : {pop_imm_c,    5'h2, 3'h2, idle_rlist_reg, riscv::OpcodeLoad};
          end
        end
      end

      INIT: begin
        if (init_push_ack && (reg_numbers_q >= 4'd1) && (reg_numbers_q <= 4'd12)) begin
          instr_o_reg = G6LCCfg.IS_XLEN64
              ? {offset_q[11:5], init_rlist_reg, 5'h2, 3'h3, offset_q[4:3], 1'b0, offset_q[1:0], riscv::OpcodeStore}
              : {offset_q[11:5], init_rlist_reg, 5'h2, 3'h2, offset_q[4:0], riscv::OpcodeStore};
        end else if (init_pop_ack && (reg_numbers_q >= 4'd1) && (reg_numbers_q <= 4'd12)) begin
          instr_o_reg = G6LCCfg.IS_XLEN64
              ? {offset_q[11:3], 1'b0, offset_q[1:0], 5'h2, 3'h3, init_rlist_reg, riscv::OpcodeLoad}
              : {offset_q[11:0], 5'h2, 3'h2, init_rlist_reg, riscv::OpcodeLoad};
        end
      end

      MOVE: begin
        if (macro_instr_type == MVSA01) begin
          if (issue_ack_i) instr_o_reg = {12'h0, 5'hB, 3'h0, xreg2, riscv::OpcodeOpImm};
        end else if (macro_instr_type == MVA01S) begin
          if (issue_ack_i) instr_o_reg = {12'h0, xreg2, 3'h0, 5'hB, riscv::OpcodeOpImm};
        end
      end

      PUSH_ADDI: begin
        if (issue_ack_i) begin
          if (G6LCCfg.IS_XLEN64) begin
            instr_o_reg = (is_macro_instr_i && is_push_type)
                ? {push_imm_m4_c, 5'h2, 3'h0, 5'h2, riscv::OpcodeOpImm}
                : {stack_adj - 12'h4, 5'h2, 3'h0, 5'h2, riscv::OpcodeOpImm};
          end else begin
            instr_o_reg = (is_macro_instr_i && is_push_type)
                ? {push_imm_c, 5'h2, 3'h0, 5'h2, riscv::OpcodeOpImm}
                : {stack_adj,  5'h2, 3'h0, 5'h2, riscv::OpcodeOpImm};
          end
        end
      end

      PUSH_POP_INSTR_2: begin
        if (is_push_type && issue_ack_i) begin
          instr_o_reg = G6LCCfg.IS_XLEN64
              ? {offset_q[11:5], store_reg_q, 5'h2, 3'h3, offset_q[4:3], 1'b0, offset_q[1:0], riscv::OpcodeStore}
              : {offset_q[11:5], store_reg_q, 5'h2, 3'h2, offset_q[4:0], riscv::OpcodeStore};
        end else if (is_pop_any && issue_ack_i) begin
          instr_o_reg = G6LCCfg.IS_XLEN64
              ? {offset_q[11:3], 1'b0, offset_q[1:0], 5'h2, 3'h3, store_reg_q, riscv::OpcodeLoad}
              : {offset_q[11:0], 5'h2, 3'h2, store_reg_q, riscv::OpcodeLoad};
        end
      end

      POPRETZ_1: begin
        unique case (popretz_inst_q)
          2'b11: if (issue_ack_i) instr_o_reg = {20'h0, 5'hA, riscv::OpcodeLui};
          2'b10: if (issue_ack_i) instr_o_reg = {12'h0, 5'hA, 3'h0, 5'hA, riscv::OpcodeOpImm};
          2'b01: if (issue_ack_i) instr_o_reg = {12'h0, 5'h1, 3'h0, 5'h0, riscv::OpcodeJalr};
          default: instr_o_reg = instr_i;
        endcase
      end

      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_state_ff
    if (~rst_ni) begin
      state_q        <= IDLE;
      popretz_inst_q <= '0;
    end else begin
      state_q        <= state_d;
      popretz_inst_q <= popretz_inst_d;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cnt_ff
    if (~rst_ni) begin
      offset_q      <= '0;
      reg_numbers_q <= '0;
      store_reg_q   <= '0;
    end else begin
      offset_q      <= offset_d;
      reg_numbers_q <= reg_numbers_d;
      store_reg_q   <= store_reg_d;
    end
  end
endmodule
