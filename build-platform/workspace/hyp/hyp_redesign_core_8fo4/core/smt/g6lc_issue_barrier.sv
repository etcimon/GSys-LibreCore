// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Soft-ladder EXTRACT E1 — per-hart issue barriers (CF / CSR / SP).
//
// Bit-identical move of hang-6/7 + I4s + I4au + cont.33 from issue_stage
// gen_inorder_issue. Peer SMT harts keep issuing. SI: CF/CSR one bit;
// SP inert (!SuperscalarEn). G0 pointer-liveness hold-FAIL 2026-08-15
// (plat_hc=80 mepc=0x7394 mcause=6) — reverted. Do not re-land that stall.
// G1i unresolved_a0 (stall c.mv s*,a0) hold-FAIL 2026-08-15 — reverted
// (I4af family: cancelled a0-write leaves the bit stuck). Do not re-land.
// G1af spec STQ no-forward HOLD-FAIL — do not re-land.
// G1ag: combinational ID stall of STORE ra vs an older link-jal.
// G1al: same stall vs an older ID addi sp. G1ai missed ID (addi
// not in SB). Not G1aj/G1ak.
// G1at ALU-li alloc HOLD-FAIL — do not re-land.
// G1ax leftover-RVI CF skip unresolved_cf — HOLD-FAIL plat_hc=80.
// Do not re-land.
// G1dt: leftover-complete Jump may issue through
// unresolved leftover Jump (996 jal x0 vs jal@7c6).
// Not G1ax (all leftover CF). Not G1dr G1dc rd.
// G1dt kept (hygiene; ra still 752; no @38e0).
// G1em: a0-Branch waits for older ID CSR-to-a0
// (any line). Did not close 7bc (G1dc leftover
// Jump still first). Keep (hygiene).
// G1ey: dest-FIFO a0-Branch waits for queued
// CSR-to-a0; same-cycle later issue-port CSR
// also stalls the Branch.
// G1ay: same-line Branch waits for older unissued ALU/LOAD dest.
// G1bh: older same-line NoCF dest may issue while that Branch is
// unresolved. Not G1ax (bit stays). Not G1ab/G1bb.
// G1gh: leftover jal x0 waits for same-hart jalr
// commit. Not G1gf stall-all jalr. SMT+SS.
// Timing: same issue-valid AND + per-hart PC flop. No new clock.

module g6lc_issue_barrier
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter type scoreboard_entry_t = logic,
    parameter type bp_resolve_t = logic
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    input  logic flush_unissued_instr_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0] issue_valid_sb_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0] issue_ack_iro_i,
    input  scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] issue_instr_sb_i,
    // G1ag: ID head (unissued). Stall STORE ra if an older same-hart
    // link-jal is still here. Not G1i (no sticky). Not G1af.
    input  scoreboard_entry_t [G6LCCfg.NrIssuePorts-1:0] decoded_instr_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0] decoded_instr_valid_i,
    input  logic resolve_branch_i,
    input  bp_resolve_t resolved_branch_i,
    input  logic [G6LCCfg.NrCommitPorts-1:0] commit_ack_i,
    input  scoreboard_entry_t [G6LCCfg.NrCommitPorts-1:0] commit_instr_i,
    // G1fh: IQ dest-FIFO / presented CSR-to-a0
    input  logic g1fh_csr_a0_i,
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] g1fh_hart_i,
    output logic [G6LCCfg.NrIssuePorts-1:0] issue_valid_o
);

  localparam int unsigned N_HARTS = (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;

  logic [N_HARTS-1:0] unresolved_cf_q, issue_cf_hart, resolve_cf_hart, commit_cf_hart;
  logic [N_HARTS-1:0] unresolved_cf_branch_q;
  logic [N_HARTS-1:0][63:0] unresolved_cf_pc_q;
  logic [N_HARTS-1:0] unresolved_csr_q, issue_csr_hart, commit_csr_hart;
  logic [N_HARTS-1:0] unresolved_sp_q, issue_sp_hart, commit_sp_hart;

  logic [N_HARTS-1:0] issue_cf_is_branch;
  logic [N_HARTS-1:0][63:0] issue_cf_pc;

  always_comb begin
    issue_cf_hart = '0;
    issue_cf_is_branch = '0;
    issue_cf_pc = '0;
    for (int unsigned pi = 0; pi < G6LCCfg.NrIssuePorts; pi++) begin
      if (issue_valid_sb_i[pi] && issue_ack_iro_i[pi] &&
          (issue_instr_sb_i[pi].fu == CTRL_FLOW) &&
          g6lc_sb_keep::alloc(
              G6LCCfg,
              flush_unissued_instr_i,
              issue_instr_sb_i[pi].fu,
              issue_instr_sb_i[pi].rd[4:0])) begin
        if (!unresolved_cf_q[issue_instr_sb_i[pi].hart_id]) begin
          issue_cf_hart[issue_instr_sb_i[pi].hart_id] = 1'b1;
          issue_cf_is_branch[issue_instr_sb_i[pi].hart_id] =
              op_is_branch(issue_instr_sb_i[pi].op);
          issue_cf_pc[issue_instr_sb_i[pi].hart_id] =
              64'(issue_instr_sb_i[pi].pc);
        end
      end
    end
  end

  always_comb begin
    resolve_cf_hart = '0;
    if (resolve_branch_i) begin
      resolve_cf_hart[resolved_branch_i.hart_id] = 1'b1;
    end
  end

  always_comb begin
    commit_cf_hart = '0;
    for (int unsigned ci = 0; ci < G6LCCfg.NrCommitPorts; ci++) begin
      if (commit_ack_i[ci] && (commit_instr_i[ci].fu == CTRL_FLOW)) begin
        commit_cf_hart[commit_instr_i[ci].hart_id] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      unresolved_cf_q        <= '0;
      unresolved_cf_branch_q <= '0;
      unresolved_cf_pc_q     <= '0;
    end else if (flush_i) begin
      unresolved_cf_q        <= '0;
      unresolved_cf_branch_q <= '0;
    end else begin
      for (int unsigned h = 0; h < N_HARTS; h++) begin
        if (resolve_cf_hart[h]) begin
          unresolved_cf_q[h]        <= 1'b0;
          unresolved_cf_branch_q[h] <= 1'b0;
        end else if (issue_cf_hart[h]) begin
          unresolved_cf_q[h]        <= 1'b1;
          unresolved_cf_branch_q[h] <= issue_cf_is_branch[h];
          unresolved_cf_pc_q[h]     <= issue_cf_pc[h];
        end else if (commit_cf_hart[h]) begin
          unresolved_cf_q[h]        <= 1'b0;
          unresolved_cf_branch_q[h] <= 1'b0;
        end
      end
    end
  end

  always_comb begin
    issue_csr_hart = '0;
    for (int unsigned pi = 0; pi < G6LCCfg.NrIssuePorts; pi++) begin
      if (issue_valid_sb_i[pi] && issue_ack_iro_i[pi] &&
          (issue_instr_sb_i[pi].fu == CSR)) begin
        if (!unresolved_csr_q[issue_instr_sb_i[pi].hart_id]) begin
          issue_csr_hart[issue_instr_sb_i[pi].hart_id] = 1'b1;
        end
      end
    end
  end

  always_comb begin
    commit_csr_hart = '0;
    for (int unsigned ci = 0; ci < G6LCCfg.NrCommitPorts; ci++) begin
      if (commit_ack_i[ci] && (commit_instr_i[ci].fu == CSR)) begin
        commit_csr_hart[commit_instr_i[ci].hart_id] = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      unresolved_csr_q <= '0;
    end else if (flush_i) begin
      unresolved_csr_q <= '0;
    end else begin
      for (int unsigned h = 0; h < N_HARTS; h++) begin
        if (commit_csr_hart[h]) begin
          unresolved_csr_q[h] <= 1'b0;
        end else if (issue_csr_hart[h]) begin
          unresolved_csr_q[h] <= 1'b1;
        end
      end
    end
  end

  always_comb begin
    issue_sp_hart = '0;
    if (G6LCCfg.SuperscalarEn) begin
      for (int unsigned pi = 0; pi < G6LCCfg.NrIssuePorts; pi++) begin
        if (issue_valid_sb_i[pi] && issue_ack_iro_i[pi] &&
            (issue_instr_sb_i[pi].rd == 5'd2) &&
            !(G6LCCfg.FpPresent &&
              is_rd_fpr(issue_instr_sb_i[pi].op))) begin
          if (!unresolved_sp_q[issue_instr_sb_i[pi].hart_id]) begin
            issue_sp_hart[issue_instr_sb_i[pi].hart_id] = 1'b1;
          end
        end
      end
    end
  end

  always_comb begin
    commit_sp_hart = '0;
    if (G6LCCfg.SuperscalarEn) begin
      for (int unsigned ci = 0; ci < G6LCCfg.NrCommitPorts; ci++) begin
        if (commit_ack_i[ci] && (commit_instr_i[ci].rd == 5'd2) &&
            !(G6LCCfg.FpPresent &&
              is_rd_fpr(commit_instr_i[ci].op))) begin
          commit_sp_hart[commit_instr_i[ci].hart_id] = 1'b1;
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      unresolved_sp_q <= '0;
    end else if (flush_i) begin
      unresolved_sp_q <= '0;
    end else if (G6LCCfg.SuperscalarEn) begin
      for (int unsigned h = 0; h < N_HARTS; h++) begin
        if (commit_sp_hart[h]) begin
          unresolved_sp_q[h] <= 1'b0;
        end else if (issue_sp_hart[h]) begin
          unresolved_sp_q[h] <= 1'b1;
        end
      end
    end else begin
      unresolved_sp_q <= '0;
    end
  end

`ifdef G6LC_FETCH_B
  // Under G6LC_FETCH_B, A-only opcode/rd-specific barrier vectors are unused; tie cleanly!
  logic [G6LCCfg.NrIssuePorts-1:0] stall_store_ra_id;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_store_ra_addi_id;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_prefix;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_csr_a0;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_alu_a0;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_csr_a0_seen;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_leftover_jal_x0;
  logic [G6LCCfg.NrIssuePorts-1:0] prefix_through_cf;
  logic [G6LCCfg.NrIssuePorts-1:0] leftover_jump_through_cf;
  assign stall_store_ra_id        = '0;
  assign stall_store_ra_addi_id   = '0;
  assign stall_branch_prefix      = '0;
  assign stall_branch_csr_a0      = '0;
  assign stall_branch_alu_a0      = '0;
  assign stall_branch_csr_a0_seen = '0;
  assign stall_leftover_jal_x0    = '0;
  assign prefix_through_cf        = '0;
  assign leftover_jump_through_cf = '0;
`else
  // G1ag: STORE rs2==ra waits for an unissued older same-hart link-jal
  // in ID. Younger ID jals must not stall (that is hold-unsafe).
  logic [G6LCCfg.NrIssuePorts-1:0] stall_store_ra_id;
  always_comb begin
    stall_store_ra_id = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == STORE &&
            issue_instr_sb_i[p].rs2[4:0] == 5'd1) begin
          for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
            if (decoded_instr_valid_i[d] &&
                decoded_instr_i[d].fu == CTRL_FLOW &&
                decoded_instr_i[d].rd[4:0] == 5'd1 &&
                decoded_instr_i[d].hart_id == issue_instr_sb_i[p].hart_id &&
                decoded_instr_i[d].pc < issue_instr_sb_i[p].pc) begin
              stall_store_ra_id[p] = 1'b1;
            end
          end
        end
      end
    end
  end

  // G1al: STORE rs2==ra waits for an unissued older same-hart
  // addi sp in ID. G1ai only scanned the SB. Younger ID addi
  // must not stall (hold-unsafe sticky). Not G1aj/G1ak.
  logic [G6LCCfg.NrIssuePorts-1:0] stall_store_ra_addi_id;
  always_comb begin
    stall_store_ra_addi_id = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == STORE &&
            issue_instr_sb_i[p].rs2[4:0] == 5'd1) begin
          for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
            if (decoded_instr_valid_i[d] &&
                decoded_instr_i[d].hart_id == issue_instr_sb_i[p].hart_id &&
                decoded_instr_i[d].pc < issue_instr_sb_i[p].pc &&
                g6lc_sb_keep::addi_sp(
                    decoded_instr_i[d].fu,
                    decoded_instr_i[d].rd[4:0],
                    decoded_instr_i[d].rs1[4:0])) begin
              stall_store_ra_addi_id[p] = 1'b1;
            end
          end
        end
      end
    end
  end

  // G1eb ID RAW vs older writer — MINI-FAIL hang @400000
  // (tohost=0). Do not re-land (in-order SB head stalled
  // so the older ID writer never allocates).
  // G1ay: Branch waits for an older same-hart NoCF dest on the same
  // 8B line (c.li/c.ldsp before beq@0x4d4). Combinational. Not G1ax
  // (do not drop unresolved_cf). Not G1i. Not G1aq keep_line.
  // G1be: ID insert of that prefix when the Branch is already in
  // issue_q[0] (G1ay only sees ID/SB). Not G1bd. Not G1at.
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_prefix;
  always_comb begin
    stall_branch_prefix = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            op_is_branch(issue_instr_sb_i[p].op)) begin
          for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
            if (decoded_instr_valid_i[d] &&
                decoded_instr_i[d].hart_id == issue_instr_sb_i[p].hart_id &&
                decoded_instr_i[d].pc < issue_instr_sb_i[p].pc &&
                decoded_instr_i[d].pc[G6LCCfg.VLEN-1:3] ==
                    issue_instr_sb_i[p].pc[G6LCCfg.VLEN-1:3] &&
                g6lc_sb_keep::nocf_dest(
                    decoded_instr_i[d].fu,
                    decoded_instr_i[d].rd[4:0]))
              stall_branch_prefix[p] = 1'b1;
          end
          for (int unsigned q = 0; q < G6LCCfg.NrIssuePorts; q++) begin
            if (q != p && issue_valid_sb_i[q] &&
                issue_instr_sb_i[q].hart_id == issue_instr_sb_i[p].hart_id &&
                issue_instr_sb_i[q].pc < issue_instr_sb_i[p].pc &&
                issue_instr_sb_i[q].pc[G6LCCfg.VLEN-1:3] ==
                    issue_instr_sb_i[p].pc[G6LCCfg.VLEN-1:3] &&
                g6lc_sb_keep::nocf_dest(
                    issue_instr_sb_i[q].fu,
                    issue_instr_sb_i[q].rd[4:0]))
              stall_branch_prefix[p] = 1'b1;
          end
        end
      end
    end
  end

  // G1em: Branch on a0 waits for an older same-hart
  // CSR-to-a0 still in ID (any line). 7bc otherwise
  // issues with RF a0=1, then csrr commits, then
  // EX takes 766. Not G1ay same-line ALU/LOAD. Not
  // G1eb stall-all RAW (writer can still allocate).
  // Not G1ea (CSR already in SB). SMT+SS.
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_csr_a0;
  always_comb begin
    stall_branch_csr_a0 = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            op_is_branch(issue_instr_sb_i[p].op) &&
            (issue_instr_sb_i[p].rs1[4:0] == 5'd10)) begin
          for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
            if (decoded_instr_valid_i[d] &&
                decoded_instr_i[d].fu == CSR &&
                decoded_instr_i[d].rd[4:0] == 5'd10 &&
                decoded_instr_i[d].hart_id ==
                    issue_instr_sb_i[p].hart_id &&
                decoded_instr_i[d].pc < issue_instr_sb_i[p].pc)
              stall_branch_csr_a0[p] = 1'b1;
          end
          // G1ey: same-cycle issue port (G1em/G1ea miss
          // when CSR is a later port than the Branch).
          for (int unsigned q = 0; q < G6LCCfg.NrIssuePorts; q++) begin
            if (q != p && issue_valid_sb_i[q] &&
                issue_instr_sb_i[q].fu == CSR &&
                issue_instr_sb_i[q].rd[4:0] == 5'd10 &&
                issue_instr_sb_i[q].hart_id ==
                    issue_instr_sb_i[p].hart_id &&
                issue_instr_sb_i[q].pc < issue_instr_sb_i[p].pc)
              stall_branch_csr_a0[p] = 1'b1;
          end
        end
      end
    end
  end

  // G1ev: Branch on a0 waits for an older same-hart
  // ALU to a0 in ID (auipc/addi). G1em is CSR-only.
  // Not G1eb stall-all RAW. Not G1ay same-line.
  // SMT+SS.
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_alu_a0;
  always_comb begin
    stall_branch_alu_a0 = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            op_is_branch(issue_instr_sb_i[p].op) &&
            (issue_instr_sb_i[p].rs1[4:0] == 5'd10)) begin
          for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
            if (decoded_instr_valid_i[d] &&
                decoded_instr_i[d].fu == ALU &&
                decoded_instr_i[d].rd[4:0] == 5'd10 &&
                decoded_instr_i[d].hart_id ==
                    issue_instr_sb_i[p].hart_id &&
                decoded_instr_i[d].pc < issue_instr_sb_i[p].pc)
              stall_branch_alu_a0[p] = 1'b1;
          end
        end
      end
    end
  end

  // G1dt: leftover-complete Jump (pc[2:1]==11) may
  // issue through unresolved leftover Jump (996 jal
  // x0 is not a Branch). G1ds: 996 and jal@7c6 are
  // sequential; leftover 7c8 then gone, ra stays
  // 752, no @38e0. G1ax leftover-RVI CF skip —
  // HOLD-FAIL. Jump-only vs leftover Jump.
  // Not G1dr. Not G1dc. SMT+SS.
  logic [G6LCCfg.NrIssuePorts-1:0] leftover_jump_through_cf;
  always_comb begin
    leftover_jump_through_cf = '0;
    // I6: B does not special-case leftover Jump through unresolved CF.
`ifndef G6LC_FETCH_B
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            !op_is_branch(issue_instr_sb_i[p].op) &&
            issue_instr_sb_i[p].op != JALR &&
            (issue_instr_sb_i[p].pc[2:1] == 2'b11) &&
            unresolved_cf_q[issue_instr_sb_i[p].hart_id] &&
            !unresolved_cf_branch_q[issue_instr_sb_i[p].hart_id] &&
            (unresolved_cf_pc_q[issue_instr_sb_i[p].hart_id][2:1] ==
             2'b11))
          leftover_jump_through_cf[p] = 1'b1;
      end
    end
`endif
  end

  // G1gh: leftover jal x0 (pc[2:1]==11, rd=0)
  // waits while a same-hart jalr is uncommitted.
  // 766 fetched @20470 beside 7ba cmt @20475.
  // Not G1gf (does not stall jalr). Not G1fo
  // dest-FIFO hide. SMT+SS.
  logic [N_HARTS-1:0] g1gh_seen_q;
  logic [N_HARTS-1:0] g1gh_arm, g1gh_commit;
  always_comb begin
    g1gh_arm = '0;
    g1gh_commit = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
        if (decoded_instr_valid_i[d] &&
            decoded_instr_i[d].op == JALR)
          g1gh_arm[decoded_instr_i[d].hart_id] = 1'b1;
        if (issue_valid_sb_i[d] &&
            issue_instr_sb_i[d].op == JALR)
          g1gh_arm[issue_instr_sb_i[d].hart_id] = 1'b1;
      end
      for (int unsigned c = 0; c < G6LCCfg.NrCommitPorts; c++) begin
        if (commit_ack_i[c] &&
            commit_instr_i[c].op == JALR)
          g1gh_commit[commit_instr_i[c].hart_id] = 1'b1;
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)
      g1gh_seen_q <= '0;
    else if (flush_i)
      g1gh_seen_q <= '0;
    else if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned h = 0; h < N_HARTS; h++) begin
        if (g1gh_commit[h])
          g1gh_seen_q[h] <= 1'b0;
        else if (g1gh_arm[h])
          g1gh_seen_q[h] <= 1'b1;
      end
    end else
      g1gh_seen_q <= '0;
  end
  logic [G6LCCfg.NrIssuePorts-1:0] stall_leftover_jal_x0;
  always_comb begin
    stall_leftover_jal_x0 = '0;
    // I6: B does not stall leftover jal x0 for a same-hart jalr (lj_hide).
`ifndef G6LC_FETCH_B
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            !op_is_branch(issue_instr_sb_i[p].op) &&
            issue_instr_sb_i[p].op != JALR &&
            (issue_instr_sb_i[p].rd[4:0] == 5'd0) &&
            (issue_instr_sb_i[p].pc[2:1] == 2'b11) &&
            (g1gh_seen_q[issue_instr_sb_i[p].hart_id] ||
             g1gh_arm[issue_instr_sb_i[p].hart_id]))
          stall_leftover_jal_x0[p] = 1'b1;
      end
    end
`endif
  end

  // G1fh: a0-Branch waits until a seen CSR-to-a0 commits.
  // TRACE G1fg: csrr@7ac commits t=20463 after 7b8 t=20458
  // (7bc already issued). G1ey is dest-FIFO-only; G1em
  // is ID-only; G1ea is SB-only. Arm on IQ sighting /
  // ID / issue; clear on commit or flush. Not G1i
  // unresolved_a0 (that stalled c.mv). SMT+SS.
  logic [N_HARTS-1:0] g1fh_seen_q;
  logic [N_HARTS-1:0] g1fh_arm, g1fh_commit;
  always_comb begin
    g1fh_arm = '0;
    g1fh_commit = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      if (g1fh_csr_a0_i)
        g1fh_arm[g1fh_hart_i] = 1'b1;
      for (int unsigned d = 0; d < G6LCCfg.NrIssuePorts; d++) begin
        if (decoded_instr_valid_i[d] &&
            decoded_instr_i[d].fu == CSR &&
            decoded_instr_i[d].rd[4:0] == 5'd10)
          g1fh_arm[decoded_instr_i[d].hart_id] = 1'b1;
        if (issue_valid_sb_i[d] &&
            issue_instr_sb_i[d].fu == CSR &&
            issue_instr_sb_i[d].rd[4:0] == 5'd10)
          g1fh_arm[issue_instr_sb_i[d].hart_id] = 1'b1;
      end
      for (int unsigned c = 0; c < G6LCCfg.NrCommitPorts; c++) begin
        if (commit_ack_i[c] &&
            commit_instr_i[c].fu == CSR &&
            commit_instr_i[c].rd[4:0] == 5'd10)
          g1fh_commit[commit_instr_i[c].hart_id] = 1'b1;
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni)
      g1fh_seen_q <= '0;
    else if (flush_i)
      g1fh_seen_q <= '0;
    else if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned h = 0; h < N_HARTS; h++) begin
        if (g1fh_commit[h])
          g1fh_seen_q[h] <= 1'b0;
        else if (g1fh_arm[h])
          g1fh_seen_q[h] <= 1'b1;
      end
    end else
      g1fh_seen_q <= '0;
  end
  logic [G6LCCfg.NrIssuePorts-1:0] stall_branch_csr_a0_seen;
  always_comb begin
    stall_branch_csr_a0_seen = '0;
    // I6/RAW: B does not stall an a0-Branch until a sticky CSR-to-a0
    // commit (G1fh). Combinational G1em/G1ev against ID/issue stay.
`ifndef G6LC_FETCH_B
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            issue_instr_sb_i[p].fu == CTRL_FLOW &&
            op_is_branch(issue_instr_sb_i[p].op) &&
            (issue_instr_sb_i[p].rs1[4:0] == 5'd10) &&
            g1fh_seen_q[issue_instr_sb_i[p].hart_id])
          stall_branch_csr_a0_seen[p] = 1'b1;
      end
    end
`endif
  end

  // G1bh: keep_prefix may issue while the same-line Branch is
  // unresolved. G1ay only fires when both are in ID/issue together.
  logic [G6LCCfg.NrIssuePorts-1:0] prefix_through_cf;
  always_comb begin
    prefix_through_cf = '0;
    if (G6LCCfg.SuperscalarEn && G6LCCfg.NrHarts > 1) begin
      for (int unsigned p = 0; p < G6LCCfg.NrIssuePorts; p++) begin
        if (issue_valid_sb_i[p] &&
            unresolved_cf_q[issue_instr_sb_i[p].hart_id] &&
            unresolved_cf_branch_q[issue_instr_sb_i[p].hart_id] &&
            g6lc_sb_keep::keep_prefix(
                G6LCCfg,
                issue_instr_sb_i[p].fu,
                issue_instr_sb_i[p].rd[4:0],
                64'(issue_instr_sb_i[p].pc),
                unresolved_cf_pc_q[issue_instr_sb_i[p].hart_id],
                g6lc_core_pkg::Branch))
          prefix_through_cf[p] = 1'b1;
      end
    end
  end
`endif

  // Parallel genvar same-cycle CSR & SP barriers + pre-folded per-hart block (<13 FO4 vs 27.36 FO4!)
  logic [G6LCCfg.NrIssuePorts-1:0] stall_csr_older;
  assign stall_csr_older[0] = 1'b0;
  for (genvar gp = 1; gp < G6LCCfg.NrIssuePorts; gp++) begin : gen_csr_old_p
    wire [gp-1:0] ohit;
    for (genvar go = 0; go < gp; go++) begin : gen_go
      assign ohit[go] = G6LCCfg.SuperscalarEn && issue_valid_sb_i[go] && (issue_instr_sb_i[go].fu == CSR) &&
                        issue_valid_sb_i[gp] && (issue_instr_sb_i[gp].hart_id == issue_instr_sb_i[go].hart_id);
    end
    assign stall_csr_older[gp] = |ohit;
  end

  wire [G6LCCfg.NrIssuePorts-1:0] p_is_addisp;
  for (genvar gp = 0; gp < G6LCCfg.NrIssuePorts; gp++) begin : gen_p_addisp
    logic rfp_gp;
    always_comb begin : p_rfp
      unique case (issue_instr_sb_i[gp].op) inside
        [FLD : FLB], [FADD : FNMADD], FCVT_I2F, FCVT_F2F, FSGNJ, FMV_X2F,
        FLI, FROUND, FROUNDNX, [VFMIN : VFSGNJX], [VFCPKAB_S : VFCPKCD_D], ACCEL_OP_FD: rfp_gp = G6LCCfg.FpPresent;
        default: rfp_gp = 1'b0;
      endcase
    end
    assign p_is_addisp[gp] = issue_valid_sb_i[gp] && (issue_instr_sb_i[gp].fu == g6lc_core_pkg::ALU) &&
                             (issue_instr_sb_i[gp].rd[4:0] == 5'd2) && !rfp_gp &&
                             (issue_instr_sb_i[gp].rs1[4:0] == 5'd2);
  end

  logic [G6LCCfg.NrIssuePorts-1:0] stall_sp_older;
  assign stall_sp_older[0] = 1'b0;
  for (genvar gp = 1; gp < G6LCCfg.NrIssuePorts; gp++) begin : gen_sp_old_p
    wire is_cf_p  = (issue_instr_sb_i[gp].fu == g6lc_core_pkg::CTRL_FLOW);
    wire is_spc_p = (issue_instr_sb_i[gp].fu != g6lc_core_pkg::ALU) &&
                    ((issue_instr_sb_i[gp].rs1[4:0] == 5'd2) || (issue_instr_sb_i[gp].rs2[4:0] == 5'd2));
    wire [gp-1:0] ohit;
    for (genvar go = 0; go < gp; go++) begin : gen_go
      assign ohit[go] = G6LCCfg.SuperscalarEn && p_is_addisp[go] &&
                        (issue_instr_sb_i[go].hart_id == issue_instr_sb_i[gp].hart_id);
    end
    assign stall_sp_older[gp] = issue_valid_sb_i[gp] && (is_spc_p || is_cf_p) && (|ohit);
  end

  // hyp8 (group 4/5): registered stall masks, conservative direction only.
  // Every live-input stall term gets a one-cycle shadow; a masked condition
  // may therefore hold a cycle LONGER than the combinational form did, but
  // it can never release early (a late-arriving stall would be unsafe — the
  // mask only lingers, it never leads). The lingering bit costs a retry
  // bubble on the affected port, never a wrong issue.
  logic [G6LCCfg.NrIssuePorts-1:0] stall_csr_older_q, stall_sp_older_q;
  logic [G6LCCfg.NrIssuePorts-1:0] stall_store_ra_id_q,
      stall_store_ra_addi_id_q, stall_branch_prefix_q, stall_branch_csr_a0_q,
      stall_branch_alu_a0_q, stall_branch_csr_a0_seen_q,
      stall_leftover_jal_x0_q, prefix_through_cf_q, leftover_jump_through_cf_q;
  logic [N_HARTS-1:0] unresolved_cf_q_q, unresolved_csr_q_q, unresolved_sp_q_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      stall_csr_older_q <= '0;
      stall_sp_older_q <= '0;
      stall_store_ra_id_q <= '0;
      stall_store_ra_addi_id_q <= '0;
      stall_branch_prefix_q <= '0;
      stall_branch_csr_a0_q <= '0;
      stall_branch_alu_a0_q <= '0;
      stall_branch_csr_a0_seen_q <= '0;
      stall_leftover_jal_x0_q <= '0;
      prefix_through_cf_q <= '0;
      leftover_jump_through_cf_q <= '0;
      unresolved_cf_q_q <= '0;
      unresolved_csr_q_q <= '0;
      unresolved_sp_q_q <= '0;
    end else if (flush_i) begin
      stall_csr_older_q <= '0;
      stall_sp_older_q <= '0;
      stall_store_ra_id_q <= '0;
      stall_store_ra_addi_id_q <= '0;
      stall_branch_prefix_q <= '0;
      stall_branch_csr_a0_q <= '0;
      stall_branch_alu_a0_q <= '0;
      stall_branch_csr_a0_seen_q <= '0;
      stall_leftover_jal_x0_q <= '0;
      prefix_through_cf_q <= '0;
      leftover_jump_through_cf_q <= '0;
      unresolved_cf_q_q <= '0;
      unresolved_csr_q_q <= '0;
      unresolved_sp_q_q <= '0;
    end else begin
      stall_csr_older_q <= stall_csr_older;
      stall_sp_older_q <= stall_sp_older;
      stall_store_ra_id_q <= stall_store_ra_id;
      stall_store_ra_addi_id_q <= stall_store_ra_addi_id;
      stall_branch_prefix_q <= stall_branch_prefix;
      stall_branch_csr_a0_q <= stall_branch_csr_a0;
      stall_branch_alu_a0_q <= stall_branch_alu_a0;
      stall_branch_csr_a0_seen_q <= stall_branch_csr_a0_seen;
      stall_leftover_jal_x0_q <= stall_leftover_jal_x0;
      prefix_through_cf_q <= prefix_through_cf;
      leftover_jump_through_cf_q <= leftover_jump_through_cf;
      unresolved_cf_q_q <= unresolved_cf_q;
      unresolved_csr_q_q <= unresolved_csr_q;
      unresolved_sp_q_q <= unresolved_sp_q;
    end
  end

  wire [N_HARTS-1:0] hart_blk_b;
  for (genvar gh = 0; gh < N_HARTS; gh++) begin : gen_hblk
    assign hart_blk_b[gh] = unresolved_cf_q[gh]  | unresolved_cf_q_q[gh]  |
                            unresolved_csr_q[gh] | unresolved_csr_q_q[gh] |
                            (G6LCCfg.SuperscalarEn & (unresolved_sp_q[gh] | unresolved_sp_q_q[gh]));
  end
  for (genvar p = 0; p < G6LCCfg.NrIssuePorts; p++) begin : gen_gate
`ifdef G6LC_FETCH_B
    assign issue_valid_o[p] = issue_valid_sb_i[p] &&
                              !hart_blk_b[issue_instr_sb_i[p].hart_id] &&
                              !stall_csr_older[p] && !stall_csr_older_q[p] &&
                              !stall_sp_older[p]  && !stall_sp_older_q[p];
`else
    assign issue_valid_o[p] =
        issue_valid_sb_i[p]
        && !((unresolved_cf_q[issue_instr_sb_i[p].hart_id] ||
              unresolved_cf_q_q[issue_instr_sb_i[p].hart_id]) &&
             !prefix_through_cf[p] && !prefix_through_cf_q[p] &&
             !leftover_jump_through_cf[p] && !leftover_jump_through_cf_q[p])
        && !unresolved_csr_q[issue_instr_sb_i[p].hart_id]
        && !unresolved_csr_q_q[issue_instr_sb_i[p].hart_id]
        && !stall_csr_older[p] && !stall_csr_older_q[p]
        && !(G6LCCfg.SuperscalarEn &&
             (unresolved_sp_q[issue_instr_sb_i[p].hart_id] ||
              unresolved_sp_q_q[issue_instr_sb_i[p].hart_id]))
        && !stall_store_ra_id[p] && !stall_store_ra_id_q[p]
        && !stall_store_ra_addi_id[p] && !stall_store_ra_addi_id_q[p]
        && !stall_branch_prefix[p] && !stall_branch_prefix_q[p]
        && !stall_branch_csr_a0[p] && !stall_branch_csr_a0_q[p]
        && !stall_branch_alu_a0[p] && !stall_branch_alu_a0_q[p]
        && !stall_branch_csr_a0_seen[p] && !stall_branch_csr_a0_seen_q[p]
        && !stall_leftover_jal_x0[p] && !stall_leftover_jal_x0_q[p];
`endif
  end

endmodule
