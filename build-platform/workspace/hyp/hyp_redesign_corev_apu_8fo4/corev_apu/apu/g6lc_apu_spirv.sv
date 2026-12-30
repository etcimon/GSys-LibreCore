// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Bounded SPIR-V-subset interpreter with an immutable 128-word program
// store. The test transport is program bytes, two integer inputs, and an
// IRQ on completion. Enable=0 elaborates no datapath. Not a Venus frontend,
// not a Mesa ICD, and not wired into g6lc_apu_sys. FeatureVirgl stays illegal.

// SpirvSubset (spirv): Bounded SPIR-V-subset interpreter, immutable program store. Default-off. Bytes+IRQ diagnostic transport; FeatureVirgl stays illegal.
// Interplay: SpirvSubset (spirv) --? ApuSys --? ExecCluster (exec). Diagnostic TB client. See AGENTS-impl-interplays.md.
module g6lc_apu_spirv
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic prog_we_i,
  input  logic [6:0] prog_idx_i,
  input  logic [31:0] prog_wdata_i,
  input  logic [7:0] prog_len_i,
  input  logic commit_i,
  input  logic start_i,
  input  logic [31:0] in_a_i,
  input  logic [31:0] in_b_i,
  output logic idle_o,
  output logic busy_o,
  output logic done_o,
  output logic fault_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  if (!Enable) begin : gen_off
    assign idle_o = 1'b1;
    assign busy_o = 1'b0;
    assign done_o = 1'b0;
    assign fault_o = 1'b0;
    assign irq_o = 1'b0;
    assign result_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | prog_we_i | commit_i | start_i |
                    (|prog_idx_i) | (|prog_wdata_i) | (|prog_len_i) |
                    (|in_a_i) | (|in_b_i);
  end else begin : gen_on
    typedef enum logic [2:0] { Idle, Run, Mul0, Mul1, Mul2, Done, Fault } state_e;
    state_e state_q;
    logic locked_q;
    logic [7:0] len_q;
    logic [7:0] pc_q, pc_p1_q, pc_p2_q, pc_p3_q, pc_p4_q;
    logic [31:0] ssa_q [APU_SPIRV_IDS];
    logic [1:0] bind_q [APU_SPIRV_IDS];
    logic [APU_SPIRV_IDS-1:0] ssa_v_q;
    logic [APU_SPIRV_IDS-1:0] bind_v_q;
    logic saw_shader_q;
    logic saw_entry_q;
    logic [31:0] in_a_q;
    logic [31:0] in_b_q;
    logic [31:0] result_q;

    // Multi-cycle 32x32 shift-add multiplier registers for OpIMul (80.95 -> < 14 FO4):
    logic [31:0] mul_a_q, mul_b_q;
    logic [4:0]  mul_dst_q;
    logic [7:0]  mul_npc_q;
    logic [31:0] mp0_q, mp1_q, mp2_q, mp3_q, mp01_q, mp23_q;

    logic [7:0] pc_p1, pc_p2, pc_p3, pc_p4;
    logic [31:0] inst0, inst1, inst2, inst3, inst4;
    logic [15:0] spv_op, spv_wc;
    logic [31:0] spv_w1, spv_w2, spv_w3, spv_w4;
    logic spv_bad_len;
    logic [8:0] spv_end;
    logic id2_ok, id3_ok, id4_ok, id1_ok;

    wire is_running_w = (state_q == Run) || (state_q == Mul0) || (state_q == Mul1) || (state_q == Mul2);
    assign idle_o = !is_running_w;
    assign busy_o = is_running_w;
    assign done_o = state_q == Done;
    assign fault_o = state_q == Fault;
    assign irq_o = state_q == Done;
    assign result_o = result_q;

    assign pc_p1 = pc_p1_q;
    assign pc_p2 = pc_p2_q;
    assign pc_p3 = pc_p3_q;
    assign pc_p4 = pc_p4_q;

    // Split IMEM into two 64-word banks + pre-registered pc_p1_q..pc_p4_q + fanout-split spv_w3/spv_end (< 16 FO4)!
    logic [31:0] imem_b0 [0:63];
    logic [31:0] imem_b1 [0:63];
    assign inst0 = (!pc_q[7])    ? (pc_q[6]    ? imem_b1[pc_q[5:0]]    : imem_b0[pc_q[5:0]])    : 32'h0;
    assign inst1 = (!pc_p1_q[7]) ? (pc_p1_q[6] ? imem_b1[pc_p1_q[5:0]] : imem_b0[pc_p1_q[5:0]]) : 32'h0;
    assign inst2 = (!pc_p2_q[7]) ? (pc_p2_q[6] ? imem_b1[pc_p2_q[5:0]] : imem_b0[pc_p2_q[5:0]]) : 32'h0;
    assign inst3 = (!pc_p3_q[7]) ? (pc_p3_q[6] ? imem_b1[pc_p3_q[5:0]] : imem_b0[pc_p3_q[5:0]]) : 32'h0;
    assign inst4 = (!pc_p4_q[7]) ? (pc_p4_q[6] ? imem_b1[pc_p4_q[5:0]] : imem_b0[pc_p4_q[5:0]]) : 32'h0;
    wire [4:0] w2_id_s = (!pc_p2_q[7]) ? (pc_p2_q[6] ? imem_b1[pc_p2_q[5:0]][4:0] : imem_b0[pc_p2_q[5:0]][4:0]) : 5'd0;
    wire [4:0] w3_id_s = (!pc_p3_q[7]) ? (pc_p3_q[6] ? imem_b1[pc_p3_q[5:0]][4:0] : imem_b0[pc_p3_q[5:0]][4:0]) : 5'd0;
    wire [4:0] w4_id_s = (!pc_p4_q[7]) ? (pc_p4_q[6] ? imem_b1[pc_p4_q[5:0]][4:0] : imem_b0[pc_p4_q[5:0]][4:0]) : 5'd0;
    assign spv_op = inst0[15:0];
    assign spv_wc = inst0[31:16];
    assign spv_w1 = inst1;
    assign spv_w2 = inst2;
    assign spv_w3 = inst3;
    assign spv_w4 = inst4;
    assign spv_end = {1'b0, pc_q} + {4'b0, inst0[20:16]};
    wire [7:0] spv_next_pc_w = pc_q + {3'b0, inst0[20:16]};
    assign spv_bad_len = (spv_wc == 16'd0) || (|spv_wc[15:5]) || (spv_wc[4:0] > 5'd16) ||
                         (pc_q >= len_q) || (spv_end > {1'b0, len_q});
    assign id1_ok = (spv_w1[31:5] == 27'd0);
    assign id2_ok = (spv_w2[31:5] == 27'd0);
    assign id3_ok = (spv_w3[31:5] == 27'd0);
    assign id4_ok = (spv_w4[31:5] == 27'd0);

    wire start_idle_w = (state_q == Idle) && !prog_we_i && !commit_i && start_i && locked_q;
    wire start_done_w = (state_q == Done) && !prog_we_i && !commit_i && start_i;
    wire start_any_w  = start_idle_w || start_done_w;
    wire run_valid_w  = (state_q == Run) && !spv_bad_len;

    // Direct 32-entry SSA reads driven from dedicated narrow w*_id_s (< 9 FO4):
    wire [31:0] ssa_v2_w = ssa_q[w2_id_s];
    wire [31:0] ssa_v3_w = ssa_q[w3_id_s];
    wire [31:0] ssa_v4_w = ssa_q[w4_id_s];
    wire [1:0]  bnd_v3_w = bind_q[w3_id_s];

    for (genvar gim = 0; gim < 64; gim++) begin : gen_imem_ff
      wire wr_b0_s = (state_q == Idle) && prog_we_i && !locked_q && !prog_idx_i[6] && (prog_idx_i[5:0] == 6'(gim));
      wire wr_b1_s = (state_q == Idle) && prog_we_i && !locked_q &&  prog_idx_i[6] && (prog_idx_i[5:0] == 6'(gim));
      for (genvar gh = 0; gh < 2; gh++) begin : g_imh
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni) begin
            imem_b0[gim][16*gh +: 16] <= '0;
            imem_b1[gim][16*gh +: 16] <= '0;
          end else begin
            if (wr_b0_s) imem_b0[gim][16*gh +: 16] <= prog_wdata_i[16*gh +: 16];
            if (wr_b1_s) imem_b1[gim][16*gh +: 16] <= prog_wdata_i[16*gh +: 16];
          end
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_bind_ff
      if (!rst_ni) begin
        bind_q   <= '{default: '0};
        bind_v_q <= '0;
      end else if (start_any_w) begin
        bind_q   <= '{default: '0};
        bind_v_q <= '0;
      end else if (run_valid_w) begin
        if ((spv_op == 16'd71) && (spv_w2 == 32'd33) && id1_ok && (spv_w3 <= 32'd2)) begin
          bind_q[spv_w1[4:0]]   <= spv_w3[1:0];
          bind_v_q[spv_w1[4:0]] <= 1'b1;
        end else if ((spv_op == 16'd65) && id2_ok && id3_ok && bind_v_q[spv_w3[4:0]]) begin
          bind_q[spv_w2[4:0]]   <= bnd_v3_w;
          bind_v_q[spv_w2[4:0]] <= 1'b1;
        end
      end
    end

    // Constant-shift combinational partial products hoisted outside always_ff (< 12 FO4):
    logic [31:0] mp_w [0:3];
    for (genvar gmb = 0; gmb < 4; gmb++) begin : gen_mp_w
      localparam int unsigned Sh = gmb * 8;
      wire [31:0] a_sh = (mul_a_q << Sh);
      wire [31:0] t0 = (mul_b_q[Sh+0] ?  a_sh        : 32'd0) + (mul_b_q[Sh+1] ? (a_sh << 1) : 32'd0);
      wire [31:0] t1 = (mul_b_q[Sh+2] ? (a_sh << 2)  : 32'd0) + (mul_b_q[Sh+3] ? (a_sh << 3) : 32'd0);
      wire [31:0] t2 = (mul_b_q[Sh+4] ? (a_sh << 4)  : 32'd0) + (mul_b_q[Sh+5] ? (a_sh << 5) : 32'd0);
      wire [31:0] t3 = (mul_b_q[Sh+6] ? (a_sh << 6)  : 32'd0) + (mul_b_q[Sh+7] ? (a_sh << 7) : 32'd0);
      assign mp_w[gmb] = (t0 + t1) + (t2 + t3);
    end
    wire [31:0] mp_s01_w = mp0_q + mp1_q;
    wire [31:0] mp_s23_w = mp2_q + mp3_q;

    wire arith_ok_w = id2_ok && id3_ok && id4_ok && ssa_v_q[spv_w3[4:0]] && ssa_v_q[spv_w4[4:0]];
    wire mul_go_w   = run_valid_w && (spv_op == 16'd132) && arith_ok_w;
    wire [31:0] add_res_w = ssa_v3_w + ssa_v4_w;
    wire [31:0] mul_res_w = mp01_q + mp23_q;

    for (genvar gm = 0; gm < 4; gm++) begin : gen_mul_ab_ff
      wire go_s = mul_go_w;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          mul_a_q[8*gm +: 8] <= '0;
          mul_b_q[8*gm +: 8] <= '0;
        end else if (go_s) begin
          mul_a_q[8*gm +: 8] <= ssa_v3_w[8*gm +: 8];
          mul_b_q[8*gm +: 8] <= ssa_v4_w[8*gm +: 8];
        end
      end
    end

    for (genvar gm = 0; gm < 4; gm++) begin : gen_mul_pp_ff
      wire m0_s = (state_q == Mul0);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          mp0_q[8*gm +: 8] <= '0; mp1_q[8*gm +: 8] <= '0;
          mp2_q[8*gm +: 8] <= '0; mp3_q[8*gm +: 8] <= '0;
        end else if (m0_s) begin
          mp0_q[8*gm +: 8] <= mp_w[0][8*gm +: 8];
          mp1_q[8*gm +: 8] <= mp_w[1][8*gm +: 8];
          mp2_q[8*gm +: 8] <= mp_w[2][8*gm +: 8];
          mp3_q[8*gm +: 8] <= mp_w[3][8*gm +: 8];
        end
      end
    end

    for (genvar gm = 0; gm < 4; gm++) begin : gen_mul_s1_ff
      wire m1_s = (state_q == Mul1);
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          mp01_q[8*gm +: 8] <= '0;
          mp23_q[8*gm +: 8] <= '0;
        end else if (m1_s) begin
          mp01_q[8*gm +: 8] <= mp_s01_w[8*gm +: 8];
          mp23_q[8*gm +: 8] <= mp_s23_w[8*gm +: 8];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_mul_ctrl_ff
      if (!rst_ni) begin
        mul_dst_q <= '0;
        mul_npc_q <= '0;
      end else if (mul_go_w) begin
        mul_dst_q <= w2_id_s;
        mul_npc_q <= spv_next_pc_w;
      end
    end

    wire ssa_wr_cst_w = run_valid_w && (spv_op == 16'd43) && id2_ok;
    wire ssa_wr_ld_w  = run_valid_w && (spv_op == 16'd61) && id2_ok && id3_ok && bind_v_q[spv_w3[4:0]] && (bnd_v3_w <= 2'd1);
    wire ssa_wr_add_w = run_valid_w && (spv_op == 16'd128) && arith_ok_w;
    wire [31:0] ssa_run_val_w = (spv_op == 16'd43) ? spv_w3 :
                                (spv_op == 16'd61) ? ((bnd_v3_w == 2'd0) ? in_a_q : in_b_q) : add_res_w;
    wire ssa_run_we_w = ssa_wr_cst_w || ssa_wr_ld_w || ssa_wr_add_w;

    for (genvar gsi = 0; gsi < APU_SPIRV_IDS; gsi++) begin : gen_ssa_ff
      wire hit_run = ssa_run_we_w && (spv_w2[4:0] == 5'(gsi));
      wire hit_mul = (state_q == Mul2) && (mul_dst_q == 5'(gsi));
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_v
        if (!rst_ni) ssa_v_q[gsi] <= 1'b0;
        else if (start_any_w) ssa_v_q[gsi] <= 1'b0;
        else if (hit_run || hit_mul) ssa_v_q[gsi] <= 1'b1;
      end
      for (genvar gh = 0; gh < 2; gh++) begin : g_sh
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)      ssa_q[gsi][16*gh +: 16] <= '0;
          else if (start_any_w) ssa_q[gsi][16*gh +: 16] <= '0;
          else if (hit_mul) ssa_q[gsi][16*gh +: 16] <= mul_res_w[16*gh +: 16];
          else if (hit_run) ssa_q[gsi][16*gh +: 16] <= ssa_run_val_w[16*gh +: 16];
        end
      end
    end

    wire res_wr_en_w = run_valid_w && (spv_op == 16'd62) && id1_ok && id2_ok &&
                       bind_v_q[spv_w1[4:0]] && (bind_q[spv_w1[4:0]] == 2'd2) && ssa_v_q[spv_w2[4:0]];

    for (genvar gh = 0; gh < 2; gh++) begin : gen_io_ff
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          in_a_q[16*gh +: 16]   <= '0;
          in_b_q[16*gh +: 16]   <= '0;
          result_q[16*gh +: 16] <= '0;
        end else begin
          if (start_any_w) begin
            in_a_q[16*gh +: 16]   <= in_a_i[16*gh +: 16];
            in_b_q[16*gh +: 16]   <= in_b_i[16*gh +: 16];
            result_q[16*gh +: 16] <= '0;
          end else if (res_wr_en_w) begin
            result_q[16*gh +: 16] <= ssa_v2_w[16*gh +: 16];
          end
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_lock_ff
      if (!rst_ni) begin
        len_q    <= '0;
        locked_q <= 1'b0;
      end else if ((state_q == Idle) && !prog_we_i && commit_i && !locked_q) begin
        locked_q <= 1'b1;
        len_q    <= prog_len_i;
      end
    end

    logic pc_adv_run_w;
    always_comb begin : p_pc_adv_dec
      pc_adv_run_w = 1'b0;
      if (run_valid_w) begin
        unique case (spv_op)
          16'd17:  pc_adv_run_w = (spv_w1 == 32'd1);
          16'd15:  pc_adv_run_w = (spv_w1 == 32'd5);
          16'd71:  pc_adv_run_w = (spv_w2 != 32'd33) || (id1_ok && (spv_w3 <= 32'd2));
          16'd43:  pc_adv_run_w = id2_ok;
          16'd59:  pc_adv_run_w = id2_ok && ((spv_w3 == 32'd12) || (spv_w3 == 32'd2));
          16'd61:  pc_adv_run_w = id2_ok && id3_ok && bind_v_q[w3_id_s] && (bnd_v3_w <= 2'd1);
          16'd65:  pc_adv_run_w = id2_ok && id3_ok && bind_v_q[w3_id_s];
          16'd128: pc_adv_run_w = arith_ok_w;
          16'd62:  pc_adv_run_w = id1_ok && id2_ok && bind_v_q[spv_w1[4:0]] && (bind_q[spv_w1[4:0]] == 2'd2) && ssa_v_q[w2_id_s];
          16'd5, 16'd14, 16'd16, 16'd19, 16'd20, 16'd21, 16'd22, 16'd23,
          16'd24, 16'd25, 16'd26, 16'd27, 16'd28, 16'd29, 16'd30, 16'd31,
          16'd32, 16'd33, 16'd54, 16'd56, 16'd72, 16'd248: pc_adv_run_w = 1'b1;
          default: pc_adv_run_w = 1'b0;
        endcase
      end
    end

    wire [7:0] next_pc_sel_w = start_any_w ? 8'd5 : ((state_q == Mul2) ? mul_npc_q : spv_next_pc_w);
    wire       pc_wr_en_w    = start_any_w || (state_q == Mul2) || pc_adv_run_w;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pc_ff
      if (!rst_ni) begin
        pc_q    <= '0;
        pc_p1_q <= 8'd1;
        pc_p2_q <= 8'd2;
        pc_p3_q <= 8'd3;
        pc_p4_q <= 8'd4;
      end else if (pc_wr_en_w) begin
        pc_q    <= next_pc_sel_w;
        pc_p1_q <= next_pc_sel_w + 8'd1;
        pc_p2_q <= next_pc_sel_w + 8'd2;
        pc_p3_q <= next_pc_sel_w + 8'd3;
        pc_p4_q <= next_pc_sel_w + 8'd4;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
      if (!rst_ni) begin
        state_q      <= Idle;
        saw_shader_q <= 1'b0;
        saw_entry_q  <= 1'b0;
      end else unique case (state_q)
        Idle: begin
          if (prog_we_i && locked_q) state_q <= Fault;
          else if (!prog_we_i && commit_i && locked_q) state_q <= Fault;
          else if (!prog_we_i && commit_i) begin
            if (prog_len_i < 8'd6 || prog_len_i > 8'(APU_SPIRV_IMEM_WORDS))
              state_q <= Fault;
          end else if (!prog_we_i && !commit_i && start_i && !locked_q) begin
            state_q <= Fault;
          end else if (!prog_we_i && !commit_i && start_i) begin
            saw_shader_q <= 1'b0;
            saw_entry_q  <= 1'b0;
            state_q      <= (imem_b0[0] != APU_SPIRV_MAGIC || imem_b0[3] > 32'(APU_SPIRV_IDS)) ? Fault : Run;
          end
        end
        Run: begin
          if (spv_bad_len) state_q <= Fault;
          else unique case (spv_op)
            16'd17: if (spv_w1 != 32'd1) state_q <= Fault;
                    else saw_shader_q <= 1'b1;
            16'd15: if (spv_w1 != 32'd5) state_q <= Fault;
                    else saw_entry_q <= 1'b1;
            16'd71: if ((spv_w2 == 32'd33) && (!id1_ok || spv_w3 > 32'd2)) state_q <= Fault;
            16'd43: if (!id2_ok) state_q <= Fault;
            16'd59: if (!id2_ok || (spv_w3 != 32'd12 && spv_w3 != 32'd2)) state_q <= Fault;
            16'd61: if (!id2_ok || !id3_ok || !bind_v_q[w3_id_s] || bnd_v3_w > 2'd1) state_q <= Fault;
            16'd65: if (!id2_ok || !id3_ok || !bind_v_q[w3_id_s]) state_q <= Fault;
            16'd128: if (!arith_ok_w) state_q <= Fault;
            16'd132: if (!arith_ok_w) state_q <= Fault;
                     else state_q <= Mul0;
            16'd62: if (!id1_ok || !id2_ok || !bind_v_q[spv_w1[4:0]] || bind_q[spv_w1[4:0]] != 2'd2 || !ssa_v_q[w2_id_s]) state_q <= Fault;
            16'd253: state_q <= (!saw_shader_q || !saw_entry_q) ? Fault : Done;
            16'd5, 16'd14, 16'd16, 16'd19, 16'd20, 16'd21, 16'd22, 16'd23,
            16'd24, 16'd25, 16'd26, 16'd27, 16'd28, 16'd29, 16'd30, 16'd31,
            16'd32, 16'd33, 16'd54, 16'd56, 16'd72, 16'd248: ;
            default: state_q <= Fault;
          endcase
        end
        Mul0: state_q <= Mul1;
        Mul1: state_q <= Mul2;
        Mul2: state_q <= Run;
        Done: begin
          if (prog_we_i || commit_i) state_q <= Fault;
          else if (start_i) begin
            saw_shader_q <= 1'b0;
            saw_entry_q  <= 1'b0;
            state_q      <= (imem_b0[0] != APU_SPIRV_MAGIC || imem_b0[3] > 32'(APU_SPIRV_IDS)) ? Fault : Run;
          end
        end
        default: ;
      endcase
    end
  end
endmodule

// SpirvSubset (spirv) enable-0 fixture: bounded SPIR-V-subset interpreter.
module g6lc_apu_spirv_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic prog_we_i,
  input  logic [6:0] prog_idx_i,
  input  logic [31:0] prog_wdata_i,
  input  logic [7:0] prog_len_i,
  input  logic commit_i,
  input  logic start_i,
  input  logic [31:0] in_a_i,
  input  logic [31:0] in_b_i,
  output logic idle_o,
  output logic busy_o,
  output logic done_o,
  output logic fault_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  g6lc_apu_spirv #(.Enable(Enable)) i_dut (.*);
endmodule
