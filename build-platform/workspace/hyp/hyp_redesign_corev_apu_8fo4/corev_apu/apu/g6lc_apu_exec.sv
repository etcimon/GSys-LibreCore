// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Native APU execution cluster: one physical FP32 FPnew FMA + integer ALU,
// four lockstep fragment-quad contexts. Predication, helper-style skip
// (no write when masked), privilege-separated micro vs shader memory,
// uniform BR, and a horizontal quad exchange. Default-off. Not a rasterizer
// or EGL.

// ExecCluster (exec): Native execution cluster: one physical FP32/integer lane, lockstep fragment-quad contexts. Default-off; FeatureVirgl stays illegal.
// Interplay: ExecBind --> ExecCluster (exec); FPnew lane, no virgl grant. See AGENTS-impl-interplays.md.
module g6lc_apu_exec
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  logic enable_i,
  input  logic cancel_i,
  input  logic start_i,
  input  logic shader_i,
  input  logic imem_we_i,
  input  logic [3:0] imem_idx_i,
  input  logic [31:0] imem_wdata_i,
  output logic idle_o,
  output logic busy_o,
  output logic fault_o,
  input  logic [1:0] dbg_thread_i,
  input  logic [2:0] dbg_reg_i,
  output logic [31:0] dbg_data_o,
  input  logic [5:0] dbg_dmem_idx_i,
  output logic [31:0] dbg_dmem_o,
  input  logic dbg_we_i,
  input  logic [31:0] dbg_wdata_i
);
  localparam bit ExecEn = ApuCfg.Enable && ApuCfg.ExecEn;
  localparam int unsigned N = APU_EXEC_THREADS;
  localparam int unsigned R = APU_EXEC_REGS;
  localparam int unsigned M = APU_EXEC_DMEM_WORDS;

  `ifndef SYNTHESIS
  initial begin
    assert (apu_cfg_legal(ApuCfg)) else $fatal(1, "APU exec: invalid configuration");
    assert (APU_EXEC_IMEM == APU_EXEC_IMEM_WORDS &&
            $bits(imem_idx_i) == $clog2(APU_EXEC_IMEM_WORDS))
      else $fatal(1, "APU exec: IMEM index is not 16 words");
    assert ($bits(dbg_thread_i) == $clog2(APU_EXEC_THREADS) &&
            $bits(dbg_reg_i) == $clog2(APU_EXEC_REGS))
      else $fatal(1, "APU exec: register index is not 8 regs");
    assert ($bits(dbg_dmem_idx_i) == $clog2(APU_EXEC_DMEM_WORDS))
      else $fatal(1, "APU exec: DMEM index is not 64 words");
  end
  `endif

  if (!ExecEn) begin : gen_off
    assign idle_o = 1'b1;
    assign busy_o = 1'b0;
    assign fault_o = 1'b0;
    assign dbg_data_o = '0;
    assign dbg_dmem_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | enable_i | cancel_i | start_i |
                    shader_i | dbg_we_i | imem_we_i | |dbg_thread_i | |dbg_reg_i |
                    |dbg_wdata_i | |imem_idx_i | |imem_wdata_i | |dbg_dmem_idx_i;
  end else begin : gen_on
    typedef enum logic [2:0] {Idle, Fetch, Issue, WaitFp, Write, Next} state_e;
    state_e state_q;
    logic [3:0] pc_q;
    logic [1:0] thread_q;
    logic shader_q, fault_q;
    logic [N-1:0] mask_q;
    logic [31:0] rf_q [N][R];
    logic [31:0] snap_q [N];
    logic [31:0] imem_q [APU_EXEC_IMEM];
    logic [31:0] dmem_q [M];
    apu_exec_inst_t inst_q;
    logic [31:0] result_q;
    logic [2:0][31:0] fp_ops;
    fpnew_pkg::operation_e fp_op;
    logic fp_mod;
    logic fp_in_v, fp_in_r, fp_out_v, fp_out_r;
    logic [31:0] fp_res;
    fpnew_pkg::status_t fp_st;
    logic [31:0] rs1, rs2, rs3, neigh, alu;
    logic [1:0] mate;
    logic pred_skip, is_fp, is_ld, is_st, is_br, take, kill, mem_bad;
    logic [31:0] ea;
    logic [$clog2(M)-1:0] widx;
    apu_exec_inst_t fetched;
    logic signed [10:0] br_tgt;
    integer t, r;

    assign kill = cancel_i || !enable_i;
    assign idle_o = state_q == Idle;
    assign busy_o = state_q != Idle;
    assign fault_o = fault_q;
    assign dbg_data_o = rf_q[dbg_thread_i][dbg_reg_i];
    assign dbg_dmem_o = dmem_q[dbg_dmem_idx_i];
    assign rs1 = rf_q[thread_q][inst_q.rs1[2:0]];
    assign rs2 = rf_q[thread_q][inst_q.rs2[2:0]];
    assign rs3 = rf_q[thread_q][inst_q.rs3[2:0]];
    assign mate = thread_q ^ 2'b01;
    assign neigh = snap_q[mate];
    assign pred_skip = inst_q.pred && !mask_q[thread_q];
    assign is_fp = inst_q.op == APU_EX_FADD || inst_q.op == APU_EX_FMUL ||
                   inst_q.op == APU_EX_FMADD || inst_q.op == APU_EX_FSUB;
    assign is_ld = inst_q.op == APU_EX_LD;
    assign is_st = inst_q.op == APU_EX_ST;
    assign fetched = apu_exec_inst_t'(imem_q[pc_q]);
    assign is_br = fetched.op == APU_EX_BR;
    assign br_tgt = $signed({7'b0, pc_q}) + $signed({{2{fetched.imm[8]}}, fetched.imm});
    assign take = state_q == Issue && !pred_skip &&
                  !(inst_q.priv && shader_q);
    assign fp_in_v = take && is_fp && state_q == Issue;
    assign fp_out_r = state_q == WaitFp;
    // Narrow 8-bit low address sum cuts 32b CPA out of widx -> dmem_q[widx] (< 14 FO4).
    wire [7:0] ea_lo8_w = rs1[7:0] + inst_q.imm[7:0];
    assign ea = rs1 + {{23{inst_q.imm[8]}}, inst_q.imm};
    assign widx = ea_lo8_w[$clog2(M)+1:2];
    assign mem_bad = (is_ld || is_st) &&
                     (ea_lo8_w[1:0] != 2'b00 || 32'(ea[31:2]) >= 32'(M) ||
                      (shader_q && 32'(ea[31:2]) >= 32'(M / 2)));

    always_comb begin
      fp_ops = '0;
      fp_op = fpnew_pkg::FMADD;
      fp_mod = 1'b0;
      unique case (inst_q.op)
        APU_EX_FADD: begin
          fp_op = fpnew_pkg::ADD;
          fp_ops[1] = rs1;
          fp_ops[2] = rs2;
        end
        APU_EX_FSUB: begin
          fp_op = fpnew_pkg::ADD;
          fp_mod = 1'b1;
          fp_ops[1] = rs1;
          fp_ops[2] = rs2;
        end
        APU_EX_FMUL: begin
          fp_op = fpnew_pkg::MUL;
          fp_ops[0] = rs1;
          fp_ops[1] = rs2;
        end
        default: begin
          fp_op = fpnew_pkg::FMADD;
          fp_ops[0] = rs1;
          fp_ops[1] = rs2;
          fp_ops[2] = rs3;
        end
      endcase
    end

    // Genvar 8x8 dmem read tree + balanced 2-level ALU mux (< 13 FO4):
    logic [31:0] dmem_grp_w [0:7];
    for (genvar gg = 0; gg < 8; gg++) begin : gen_dmem_rd
      assign dmem_grp_w[gg] = dmem_q[{gg[2:0], widx[2:0]}];
    end
    wire [31:0] alu_ld_w    = dmem_grp_w[widx[5:3]];
    wire [31:0] alu_iadd_w  = rs1 + rs2;
    wire [31:0] alu_isub_w  = rs1 - rs2;
    wire        alu_cmplt_w = ($signed(rs1) < $signed(rs2));
    wire [31:0] alu_ldc_w   = imem_q[pc_q + 4'd1];
    logic [31:0] alu_non_arith_w;
    always_comb begin : p_alu_non_arith
      unique case (inst_q.op)
        APU_EX_LDI:     alu_non_arith_w = {{23{inst_q.imm[8]}}, inst_q.imm};
        APU_EX_LDC:     alu_non_arith_w = alu_ldc_w;
        APU_EX_MOV:     alu_non_arith_w = rs1;
        APU_EX_FNEG:    alu_non_arith_w = rs1 ^ 32'h8000_0000;
        APU_EX_TID:     alu_non_arith_w = 32'(thread_q);
        APU_EX_IAND:    alu_non_arith_w = rs1 & rs2;
        APU_EX_IOR:     alu_non_arith_w = rs1 | rs2;
        APU_EX_IXOR:    alu_non_arith_w = rs1 ^ rs2;
        APU_EX_QUADX:   alu_non_arith_w = neigh;
        APU_EX_SETMASK: alu_non_arith_w = {31'h0, rs1[0]};
        default:        alu_non_arith_w = '0;
      endcase
    end
    wire is_arith_sel = (inst_q.op == APU_EX_IADD) || (inst_q.op == APU_EX_ISUB);
    wire [31:0] alu_arith_w = (inst_q.op == APU_EX_ISUB) ? alu_isub_w : alu_iadd_w;
    wire [31:0] alu_spec_w  = (inst_q.op == APU_EX_LD) ? alu_ld_w : {31'h0, alu_cmplt_w};
    wire is_spec_sel  = (inst_q.op == APU_EX_LD) || (inst_q.op == APU_EX_CMPLT);
    assign alu = is_spec_sel ? alu_spec_w : (is_arith_sel ? alu_arith_w : alu_non_arith_w);

    g6lc_apu_fpnew_fma #(
      .FpFormat(fpnew_pkg::FP32),
      .NumPipeRegs(1),
      .PipeConfig(fpnew_pkg::BEFORE),
      .TagType(logic),
      .AuxType(logic)
    ) i_fma (
      .clk_i, .rst_ni,
      .operands_i(fp_ops), .is_boxed_i(3'b111),
      .rnd_mode_i(fpnew_pkg::RNE), .op_i(fp_op), .op_mod_i(fp_mod),
      .tag_i(1'b0), .mask_i(1'b1), .aux_i(1'b0),
      .in_valid_i(fp_in_v), .in_ready_o(fp_in_r),
      .flush_i(kill),
      .result_o(fp_res), .status_o(fp_st),
      .extension_bit_o(), .tag_o(), .mask_o(), .aux_o(),
      .out_valid_o(fp_out_v), .out_ready_i(fp_out_r),
      .busy_o(), .reg_ena_i('0), .early_out_valid_o()
    );

    wire issue_fault_w = (inst_q.priv && shader_q) ||
                         ((inst_q.op == APU_EX_LDC) && (pc_q == 4'(APU_EXEC_IMEM - 1))) ||
                         (!pred_skip && mem_bad);
    wire fetch_fault_w = (shader_q && fetched.priv) || (fetched.op > APU_EX_LDC) ||
                         fetched.rd[3] || fetched.rs1[3] || fetched.rs2[3] || fetched.rs3[3];

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_imem_ff
      if (!rst_ni) begin
        for (int k = 0; k < APU_EXEC_IMEM; k++) imem_q[k] <= '0;
      end else if (!kill && (state_q == Idle) && !start_i && !(dbg_we_i && dbg_reg_i != 0) && imem_we_i) begin
        imem_q[imem_idx_i] <= imem_wdata_i;
      end
    end

    for (genvar gm = 0; gm < M; gm++) begin : gen_dmem_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) dmem_q[gm] <= '0;
        else if (!kill && (state_q == Write) && is_st && (widx == 6'(gm))) dmem_q[gm] <= rs2;
      end
    end

    wire rf_wb_en_w = !kill && (state_q == Write) && !is_st &&
                      (inst_q.op != APU_EX_SETMASK) && (inst_q.op != APU_EX_CMPLT);
    wire rf_dbg_en_w = !kill && (state_q == Idle) && !start_i && dbg_we_i;
    for (genvar gt = 0; gt < N; gt++) begin : gen_rf_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_snap_ff
        if (!rst_ni) snap_q[gt] <= '0;
        else if (!kill && (state_q == Fetch)) snap_q[gt] <= rf_q[gt][fetched.rs1[2:0]];
      end
      assign rf_q[gt][0] = 32'h0;
      for (genvar gr = 1; gr < R; gr++) begin : gen_reg
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) rf_q[gt][gr] <= '0;
          else if (rf_dbg_en_w && (dbg_thread_i == 2'(gt)) && (dbg_reg_i == 3'(gr)))
            rf_q[gt][gr] <= dbg_wdata_i;
          else if (rf_wb_en_w && (thread_q == 2'(gt)) && (inst_q.rd[2:0] == 3'(gr)))
            rf_q[gt][gr] <= result_q;
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pipe_ff
      if (!rst_ni) begin
        inst_q   <= '0;
        result_q <= '0;
      end else if (!kill) begin
        if (state_q == Fetch) inst_q <= fetched;
        if ((state_q == Issue) && !issue_fault_w && !pred_skip && !is_fp)
          result_q <= alu;
        else if ((state_q == WaitFp) && fp_out_v)
          result_q <= fp_res;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
      if (!rst_ni) begin
        state_q  <= Idle;
        pc_q     <= '0;
        thread_q <= '0;
        shader_q <= 1'b0;
        fault_q  <= 1'b0;
        mask_q   <= {N{1'b1}};
      end else if (kill) begin
        state_q <= Idle;
        fault_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (start_i) begin
          pc_q     <= '0;
          thread_q <= '0;
          shader_q <= shader_i;
          fault_q  <= 1'b0;
          mask_q   <= {N{1'b1}};
          state_q  <= Fetch;
        end
        Fetch: begin
          thread_q <= '0;
          if (fetch_fault_w) begin
            fault_q <= 1'b1; state_q <= Idle;
          end else if (fetched.op == APU_EX_HALT) begin
            state_q <= Idle;
          end else if (fetched.op == APU_EX_NOP) begin
            pc_q <= pc_q + 4'd1; state_q <= Fetch;
          end else if (fetched.op == APU_EX_BR) begin
            if (|mask_q) begin
              if (br_tgt < 0 || br_tgt >= $signed(11'(APU_EXEC_IMEM))) begin
                fault_q <= 1'b1; state_q <= Idle;
              end else begin
                pc_q <= br_tgt[3:0]; state_q <= Fetch;
              end
            end else begin
              pc_q <= pc_q + 4'd1; state_q <= Fetch;
            end
          end else state_q <= Issue;
        end
        Issue: begin
          if (issue_fault_w) begin
            fault_q <= 1'b1; state_q <= Idle;
          end else if (pred_skip) state_q <= Next;
          else if (is_fp) begin
            if (fp_in_v && fp_in_r) state_q <= WaitFp;
          end else state_q <= Write;
        end
        WaitFp: if (fp_out_v) state_q <= Write;
        Write: begin
          if (!is_st && ((inst_q.op == APU_EX_SETMASK) || (inst_q.op == APU_EX_CMPLT)))
            mask_q[thread_q] <= result_q[0];
          state_q <= Next;
        end
        Next: begin
          if (thread_q == 2'(N - 1)) begin
            if (inst_q.op == APU_EX_LDC) begin
              if (pc_q >= 4'(APU_EXEC_IMEM - 2)) state_q <= Idle;
              else begin pc_q <= pc_q + 4'd2; state_q <= Fetch; end
            end else begin
              pc_q <= pc_q + 4'd1; state_q <= Fetch;
            end
          end else begin
            thread_q <= thread_q + 2'd1;
            state_q  <= Issue;
          end
        end
        default: state_q <= Idle;
      endcase
    end

    logic unused_tm, unused_st;
    assign unused_tm = testmode_i;
    assign unused_st = |fp_st;
  end
endmodule
