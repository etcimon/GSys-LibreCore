// hyp8 provenance: ADAPTED (sv-timing emit base, registered lookup + credit)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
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
// Author: Florian Zaruba, ETH Zurich
// Date: 05.05.2017
// Description: Buffer to hold CSR address, this acts like a functional unit
//              to the scoreboard.
//
// hyp8 (group 6): on the OoO path the per-tid commit lookup and the
// dispatch credit are combinational:
//   - csr_addr_o is a combinational table read keyed by csr_commit_tid_i;
//     csr_commit_i only releases the matching record, it never gates the
//     address (a commit that has not happened yet must not starve the
//     lookup of its own request).
//   - the table is allocated at DISPATCH (disp_valid_i strobes, lane
//     order) — a resource released in commit order is owned in program
//     order (r33); the IQ-age frontier is a filter, not the owner.
//   - csr_credit_o is the post-sweep free count the dispatch group gate
//     compares against; csr_ready_o at the IRO/arbitrer is constant-true
//     because every granted CSR already owns an entry (asserted).
// The in-order (OoOEn==0) single-entry path keeps its emit timing
// bit-identically.


module csr_buffer
  import g6lc_core_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty,
    parameter g6lc_hyp_pkg::g6lc_hyp_cfg_t HypCfg = g6lc_hyp_pkg::HypDefault,
    parameter type fu_data_t = logic
) (
    // Subsystem Clock - SUBSYSTEM
    input logic clk_i,
    // Asynchronous reset active low - SUBSYSTEM
    input logic rst_ni,
    // Flush CSR - CONTROLLER
    input logic flush_i,
    // OoO: drop table entries whose scoreboard slot was cancelled - ISSUE_STAGE
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,
    // OoO: scoreboard issued mask — a table entry whose owner slot is no
    // longer live is dead regardless of how a cancel raced the free.
    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_live_i,
    // OoO dispatch allocation strobes - ISSUE_STAGE: one per issue lane,
    // pulsed the cycle the dispatch group that owns the lane is consumed
    // by the IQ. The table allocates at dispatch in lane order so a
    // resource released in commit order is owned in program order (r33).
    input  logic [G6LCCfg.NrIssuePorts-1:0] disp_valid_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][G6LCCfg.TRANS_ID_BITS-1:0] disp_tid_i,
    input  logic [G6LCCfg.NrIssuePorts-1:0][11:0] disp_addr_i,
    // OoO: free entries after the sweeps, read by the dispatch group gate.
    output logic [g6lc_ooo_pkg::ooo_csr_credit_bits(G6LCCfg)-1:0] csr_credit_o,
    // rfix131a-02 context barrier - ISSUE_STAGE, FRONTEND: a CSR-class
    // instruction (fu == CSR: CSR access, xRET, ECALL/EBREAK, WFI, fences)
    // is in flight between its dispatch and the cycle after its commit.
    // These are the only instructions that change the privilege /
    // translation context, and they do it when they commit; while this is
    // high nothing younger is dispatched and the frontend issues no fetch
    // request, so nothing executes, walks or fetches under a context an
    // older in-flight instruction is about to replace.
    output logic ctx_hold_o,
    // FU data needed to execute instruction - ISSUE_STAGE
    input fu_data_t fu_data_i,
    // CSR FU is ready - ISSUE_STAGE
    output logic csr_ready_o,
    // CSR instruction is valid - ISSUE_STAGE
    input logic csr_valid_i,
    // CSR buffer result - ISSUE_STAGE
    output logic [G6LCCfg.XLEN-1:0] csr_result_o,
    // commit the pending CSR OP - TO_BE_COMPLETED
    input logic csr_commit_i,
    // trans_id of the committing CSR (OoO only) - COMMIT_STAGE
    input logic [G6LCCfg.TRANS_ID_BITS-1:0] csr_commit_tid_i,
    // CSR address to write - COMMIT_STAGE
    output logic [11:0] csr_addr_o
);

  // An atomic dispatch group must fit when the table is empty. In-order
  // retains one entry; one-/two-issue OoO retains its two-entry table.
  localparam int unsigned DEPTH = g6lc_ooo_pkg::ooo_csr_slots(G6LCCfg);
  localparam int unsigned CREDIT_W = g6lc_ooo_pkg::ooo_csr_credit_bits(G6LCCfg);

  typedef struct packed {
    logic [11:0] csr_address;
    logic [G6LCCfg.TRANS_ID_BITS-1:0] tid;
    logic        valid;
  } csr_ent_t;

  csr_ent_t tab_d[DEPTH], tab_q[DEPTH];

  // control logic, scoreboard signals
  assign csr_result_o = fu_data_i.operand_a;

  if (!G6LCCfg.OoOEn) begin : gen_inorder
    assign csr_addr_o = tab_q[0].csr_address;
    // No OoO dispatch consumer exists in this profile.
    assign csr_credit_o = '0;
    assign ctx_hold_o   = 1'b0;

    // write logic
    always_comb begin : write
      tab_d = tab_q;
      // by default we are ready
      csr_ready_o = 1'b1;
      // if we have a valid uncommitted csr req or are just getting one WITHOUT a commit in, we are not ready
      // Depth one on purpose: a second CSR must not be accepted before the first
      // retires, or the two side effects could be applied out of program order.
      if ((tab_q[0].valid || csr_valid_i) && ~csr_commit_i) csr_ready_o = 1'b0;
      // if we got a valid from the scoreboard
      // store the CSR address
      if (csr_valid_i) begin
        tab_d[0].csr_address = fu_data_i.operand_b[11:0];
        tab_d[0].valid       = 1'b1;
      end
      // if we get a commit and no new valid instruction -> clear the valid bit
      if (csr_commit_i && ~csr_valid_i) begin
        tab_d[0].valid = 1'b0;
      end
      // clear the buffer if we flushed
      if (flush_i) tab_d[0].valid = 1'b0;
    end
  end else begin : gen_ooo
    // r33: the table is owned at DISPATCH in program order — a resource
    // released in commit order must be allocated in program order; the
    // IQ-age frontier is a filter, not the owner. disp_valid_i pulses once
    // per CSR lane at the consume edge; csr_credit_o is what the dispatch
    // group gate compares against. csr_valid_i no longer allocates: every
    // CSR granted at the FU already owns an entry (asserted below), so
    // csr_ready_o is constant-true for the IRO/arbitrer take gate.
    // Post-sweep free vector: an entry is free when invalid, dead-owner,
    // cancelled, or released by this cycle's commit. The dispatch credit
    // and the r35 parallel allocation picks both read it.
    wire [DEPTH-1:0] free_v;
    for (genvar i = 0; i < DEPTH; i++) begin : gen_free_v
      assign free_v[i] = !tab_q[i].valid
          || !sb_live_i[tab_q[i].tid]
          || cancelled_mask_i[tab_q[i].tid]
          || (csr_commit_i && (tab_q[i].tid == csr_commit_tid_i));
    end
    // Parallel 4b LUT popcount replaces serial DEPTH loop on free_count (<12 FO4!)
    wire [7:0] fv_pad8 = 8'(free_v);
    logic [2:0] fc_lo4, fc_hi4;
    always_comb begin : p_fc_lo
      unique case (fv_pad8[3:0])
        4'h0: fc_lo4 = 3'd0; 4'h1: fc_lo4 = 3'd1; 4'h2: fc_lo4 = 3'd1; 4'h3: fc_lo4 = 3'd2;
        4'h4: fc_lo4 = 3'd1; 4'h5: fc_lo4 = 3'd2; 4'h6: fc_lo4 = 3'd2; 4'h7: fc_lo4 = 3'd3;
        4'h8: fc_lo4 = 3'd1; 4'h9: fc_lo4 = 3'd2; 4'ha: fc_lo4 = 3'd2; 4'hb: fc_lo4 = 3'd3;
        4'hc: fc_lo4 = 3'd2; 4'hd: fc_lo4 = 3'd3; 4'he: fc_lo4 = 3'd3; default: fc_lo4 = 3'd4;
      endcase
    end
    always_comb begin : p_fc_hi
      unique case (fv_pad8[7:4])
        4'h0: fc_hi4 = 3'd0; 4'h1: fc_hi4 = 3'd1; 4'h2: fc_hi4 = 3'd1; 4'h3: fc_hi4 = 3'd2;
        4'h4: fc_hi4 = 3'd1; 4'h5: fc_hi4 = 3'd2; 4'h6: fc_hi4 = 3'd2; 4'h7: fc_hi4 = 3'd3;
        4'h8: fc_hi4 = 3'd1; 4'h9: fc_hi4 = 3'd2; 4'ha: fc_hi4 = 3'd2; 4'hb: fc_hi4 = 3'd3;
        4'hc: fc_hi4 = 3'd2; 4'hd: fc_hi4 = 3'd3; 4'he: fc_hi4 = 3'd3; default: fc_hi4 = 3'd4;
      endcase
    end
    int unsigned free_count;
    assign free_count   = 32'(fc_lo4) + 32'(fc_hi4);
    assign csr_credit_o = CREDIT_W'(fc_lo4) + CREDIT_W'(fc_hi4);
    // rfix131a-02 context barrier. An entry is live from the dispatch
    // consume edge (allocation) to the commit edge (release) of its owner;
    // a squashed owner drops out through the same liveness terms the credit
    // uses. rel_q covers the cycle after the commit: the context registers
    // changed at that edge and the registered flush decision of the CSR
    // (controller flush_csr_i) and the frontend redirect are presented in
    // it. Everything read here is registered state.
    logic [DEPTH-1:0] ctx_live;
    logic             ctx_rel_q;
    for (genvar i = 0; i < DEPTH; i++) begin : gen_ctx_live
      assign ctx_live[i] = tab_q[i].valid && sb_live_i[tab_q[i].tid] &&
                           !cancelled_mask_i[tab_q[i].tid];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) ctx_rel_q <= 1'b0;
      else ctx_rel_q <= csr_commit_i;
    end
`ifdef G6LC_MUT_CTX_BARRIER_OFF
    // Review mutation: no barrier (the pre-rfix131a behaviour) --
    // hyp8_ctx_switch_clean must show its stale-context records.
    assign ctx_hold_o = 1'b0;
`else
    assign ctx_hold_o = (|ctx_live) || ctx_rel_q;
`endif
    // Already-allocated: the presented CSR always owns an entry.
    assign csr_ready_o = 1'b1;

    // The commit stage reads the address of the CSR it is retiring,
    // identified by trans_id -- issue order and commit order no longer
    // coincide. hyp8: the match is combinational on the live table keyed
    // by csr_commit_tid_i alone; csr_commit_i only releases the record
    // (in write_ooo below) and never gates the address.
    // r42-T item 23 (A22): the tid match is one-hot0 (a tid occupies at
    // most one table entry), so the serial last-match loop is a parallel
    // OR of exclusive arms.
    // Per-bit column OR replaces DEPTH serial OR loop on csr_addr_o!
    for (genvar ab = 0; ab < 12; ab++) begin : gen_csr_addr_b
      wire [DEPTH-1:0] acol;
      for (genvar i = 0; i < DEPTH; i++) begin : gen_i
        assign acol[i] = tab_q[i].valid && (tab_q[i].tid == csr_commit_tid_i) && tab_q[i].csr_address[ab];
      end
      assign csr_addr_o[ab] = |acol;
    end

    //pragma translate_off
    logic commit_hit;
    always_comb begin
      commit_hit = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_q[i].valid && (tab_q[i].tid == csr_commit_tid_i))
          commit_hit = 1'b1;
    end
    always_ff @(posedge clk_i) begin
      if (rst_ni && csr_commit_i) begin
        if (!commit_hit) $error("csr commit without table entry");
      end
    end
    // r42-T item 23 equivalence: parallel OR vs serial last-match.
    logic [11:0] ref_addr;
    always_comb begin
      ref_addr = '0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_q[i].valid && (tab_q[i].tid == csr_commit_tid_i))
          ref_addr = tab_q[i].csr_address;
    end
    int unsigned t2_csrb_addr_n = 0;
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        t2_csrb_addr_n <= t2_csrb_addr_n + 1;
        g6lc_t2_csrb_addr_eq: assert (csr_addr_o === ref_addr)
          else $error("csr_buffer: equiv commit addr");
      end
    end
    //pragma translate_on

    localparam int unsigned NP = G6LCCfg.NrIssuePorts;
    logic alloc_dropped;
    logic [NP-1:0] allocated;
    int unsigned alloc_ent [NP];
    logic [NP-1:0] alloc_ok;
    // The arriving allocation is qualified against the cancel mask: a CSR
    // whose scoreboard slot is cancelled/drop-committed on the same edge
    // must not allocate — its slot is freed at that edge so the entry would
    // leak forever (r14x wedge: tid=5 never released).
`ifdef G6LC_MUT_CSRTAB_LEAK
    // Review-only mutation: the unqualified arrival — a cancelled dispatch
    // strobe still allocates a table entry.
    assign alloc_ok = disp_valid_i;
`elsif G6LC_MUT_CSRTAB_IRO_ALLOC
    // Review-only mutation (r33): allocation back at the IRO grant — a
    // younger, operand-ready CSR can take the last entry while an older
    // one stalls in the arbiter (the admission-order inversion).
    assign alloc_ok[0] = csr_valid_i && !cancelled_mask_i[fu_data_i.trans_id]
                       && !flush_i;
    if (NP > 1) assign alloc_ok[NP-1:1] = '0;
`else
    // r33: entries allocate at dispatch — the IQ consume strobes arrive in
    // lane order, so the oldest dispatched CSR always owns an entry before
    // any younger one issues.
    for (genvar p = 0; p < NP; p++) begin : gen_alloc_ok
      assign alloc_ok[p] = disp_valid_i[p] &&
          !cancelled_mask_i[disp_tid_i[p]] && !flush_i;
    end
`endif
`ifdef G6LC_MUT_CSRTAB_IRO_ALLOC
    always_comb begin : write_ooo_mut_iro
      tab_d = tab_q;
      allocated = '0;
      for (int unsigned p = 0; p < NP; p++) alloc_ent[p] = 0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_d[i].valid && !sb_live_i[tab_d[i].tid]) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_d[i].valid && cancelled_mask_i[tab_d[i].tid]) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (csr_commit_i && tab_d[i].valid && (tab_q[i].tid == csr_commit_tid_i)) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (alloc_ok[0] && !allocated[0] && !tab_d[i].valid) begin
          tab_d[i].valid       = 1'b1;
          tab_d[i].tid         = fu_data_i.trans_id;
          tab_d[i].csr_address = fu_data_i.operand_b[11:0];
          allocated[0]         = 1'b1;
          alloc_ent[0]         = i;
        end
      if (flush_i) for (int unsigned i = 0; i < DEPTH; i++) tab_d[i].valid = 1'b0;
      alloc_dropped = |(alloc_ok & ~allocated);
    end
`elsif G6LC_MUT_T1_CSRALLOC
    always_comb begin : write_ooo_mut_t1
      tab_d = tab_q;
      allocated = '0;
      for (int unsigned p = 0; p < NP; p++) alloc_ent[p] = 0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_d[i].valid && !sb_live_i[tab_d[i].tid]) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_d[i].valid && cancelled_mask_i[tab_d[i].tid]) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (csr_commit_i && tab_d[i].valid && (tab_q[i].tid == csr_commit_tid_i)) tab_d[i].valid = 1'b0;
      for (int unsigned p = 0; p < NP; p++)
        for (int unsigned i = 0; i < DEPTH; i++)
          if (alloc_ok[p] && !allocated[p] && !tab_d[i].valid) begin
            tab_d[i].valid       = 1'b1;
            tab_d[i].tid         = disp_tid_i[p];
            tab_d[i].csr_address = disp_addr_i[p];
            allocated[p]         = 1'b1;
            alloc_ent[p]         = i;
          end
      if (flush_i) for (int unsigned i = 0; i < DEPTH; i++) tab_d[i].valid = 1'b0;
      alloc_dropped = |(alloc_ok & ~allocated);
    end
`elsif G6LC_MUT_CSRTAB_LEAK
    always_comb begin : write_ooo_mut_leak
      tab_d = tab_q;
      allocated = '0;
      for (int unsigned p = 0; p < NP; p++) alloc_ent[p] = 0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (tab_d[i].valid && cancelled_mask_i[tab_d[i].tid]) tab_d[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (csr_commit_i && tab_d[i].valid && (tab_q[i].tid == csr_commit_tid_i)) tab_d[i].valid = 1'b0;
      for (int unsigned p = 0; p < NP; p++)
        for (int unsigned i = 0; i < DEPTH; i++)
          if (alloc_ok[p] && !allocated[p] && !tab_d[i].valid) begin
            tab_d[i].valid       = 1'b1;
            tab_d[i].tid         = disp_tid_i[p];
            tab_d[i].csr_address = disp_addr_i[p];
            allocated[p]         = 1'b1;
            alloc_ent[p]         = i;
          end
      if (flush_i) for (int unsigned i = 0; i < DEPTH; i++) tab_d[i].valid = 1'b0;
      alloc_dropped = csr_valid_i && !allocated[0] && !flush_i;
    end
`else
    // Exact parallel rank-matching allocation: active lane p (rank = popcount(alloc_ok[p-1:0]))
    // matches free slot i (rank = popcount(free_v[i-1:0])) with ZERO port-to-port ripple (<14 FO4!)
    wire [7:0] aok8 = 8'(alloc_ok);
    wire [NP-1:0][3:0]    req_rk;
    wire [DEPTH-1:0][3:0] free_rk;
    for (genvar gp = 0; gp < NP; gp++) begin : gen_req_rk
      wire [7:0] pre = aok8 & 8'((1 << gp) - 1);
      logic [2:0] rlo, rhi;
      always_comb begin : p_rk
        unique case (pre[3:0])
          4'h0: rlo = 3'd0; 4'h1: rlo = 3'd1; 4'h2: rlo = 3'd1; 4'h3: rlo = 3'd2;
          4'h4: rlo = 3'd1; 4'h5: rlo = 3'd2; 4'h6: rlo = 3'd2; 4'h7: rlo = 3'd3;
          4'h8: rlo = 3'd1; 4'h9: rlo = 3'd2; 4'ha: rlo = 3'd2; 4'hb: rlo = 3'd3;
          4'hc: rlo = 3'd2; 4'hd: rlo = 3'd3; 4'he: rlo = 3'd3; default: rlo = 3'd4;
        endcase
        unique case (pre[7:4])
          4'h0: rhi = 3'd0; 4'h1: rhi = 3'd1; 4'h2: rhi = 3'd1; 4'h3: rhi = 3'd2;
          4'h4: rhi = 3'd1; 4'h5: rhi = 3'd2; 4'h6: rhi = 3'd2; 4'h7: rhi = 3'd3;
          4'h8: rhi = 3'd1; 4'h9: rhi = 3'd2; 4'ha: rhi = 3'd2; 4'hb: rhi = 3'd3;
          4'hc: rhi = 3'd2; 4'hd: rhi = 3'd3; 4'he: rhi = 3'd3; default: rhi = 3'd4;
        endcase
      end
      assign req_rk[gp] = 4'(rlo) + 4'(rhi);
    end
    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_free_rk
      wire [7:0] pre = fv_pad8 & 8'((1 << gi) - 1);
      logic [2:0] flo, fhi;
      always_comb begin : p_fk
        unique case (pre[3:0])
          4'h0: flo = 3'd0; 4'h1: flo = 3'd1; 4'h2: flo = 3'd1; 4'h3: flo = 3'd2;
          4'h4: flo = 3'd1; 4'h5: flo = 3'd2; 4'h6: flo = 3'd2; 4'h7: flo = 3'd3;
          4'h8: flo = 3'd1; 4'h9: flo = 3'd2; 4'ha: flo = 3'd2; 4'hb: flo = 3'd3;
          4'hc: flo = 3'd2; 4'hd: flo = 3'd3; 4'he: flo = 3'd3; default: flo = 3'd4;
        endcase
        unique case (pre[7:4])
          4'h0: fhi = 3'd0; 4'h1: fhi = 3'd1; 4'h2: fhi = 3'd1; 4'h3: fhi = 3'd2;
          4'h4: fhi = 3'd1; 4'h5: fhi = 3'd2; 4'h6: fhi = 3'd2; 4'h7: fhi = 3'd3;
          4'h8: fhi = 3'd1; 4'h9: fhi = 3'd2; 4'ha: fhi = 3'd2; 4'hb: fhi = 3'd3;
          4'hc: fhi = 3'd2; 4'hd: fhi = 3'd3; 4'he: fhi = 3'd3; default: fhi = 3'd4;
        endcase
      end
      assign free_rk[gi] = 4'(flo) + 4'(fhi);
    end

    wire [NP-1:0][DEPTH-1:0] take_pi;
    for (genvar gp = 0; gp < NP; gp++) begin : gen_take_p
      for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_take_i
        assign take_pi[gp][gi] = alloc_ok[gp] & free_v[gi] & (req_rk[gp] == free_rk[gi]);
      end
      assign allocated[gp] = |take_pi[gp];
      always_comb begin : p_ae
        alloc_ent[gp] = 0;
        for (int unsigned i = 0; i < DEPTH; i++)
          if (take_pi[gp][i]) alloc_ent[gp] = i;
      end
    end

    for (genvar gi = 0; gi < DEPTH; gi++) begin : gen_tab_slot_d
      wire [NP-1:0] slot_p;
      for (genvar gp = 0; gp < NP; gp++) begin : gen_sp
        assign slot_p[gp] = take_pi[gp][gi];
      end
      wire slot_wr = |slot_p;
      wire [G6LCCfg.TRANS_ID_BITS-1:0] wr_tid;
      wire [11:0]                      wr_addr;
      for (genvar tb = 0; tb < G6LCCfg.TRANS_ID_BITS; tb++) begin : gen_tb
        wire [NP-1:0] tcol;
        for (genvar gp = 0; gp < NP; gp++) begin : gen_gp
          assign tcol[gp] = slot_p[gp] & disp_tid_i[gp][tb];
        end
        assign wr_tid[tb] = |tcol;
      end
      for (genvar ab = 0; ab < 12; ab++) begin : gen_ab
        wire [NP-1:0] acol;
        for (genvar gp = 0; gp < NP; gp++) begin : gen_gp
          assign acol[gp] = slot_p[gp] & disp_addr_i[gp][ab];
        end
        assign wr_addr[ab] = |acol;
      end
      assign tab_d[gi].valid       = flush_i ? 1'b0 : (slot_wr ? 1'b1    : ~free_v[gi]);
      assign tab_d[gi].tid         = slot_wr ? wr_tid  : tab_q[gi].tid;
      assign tab_d[gi].csr_address = slot_wr ? wr_addr : tab_q[gi].csr_address;
    end
    assign alloc_dropped = |(alloc_ok & ~allocated);
`endif

    //pragma translate_off
    logic csrtab_trace;
    longint unsigned ct_cyc;
    initial csrtab_trace = 1'($test$plusargs("csrtab_trace"));
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) ct_cyc <= '0;
      else ct_cyc <= ct_cyc + 1;
    end
    always_ff @(posedge clk_i) begin
      if (rst_ni && alloc_dropped) $error("csr_buffer: CSR dispatch strobe with no free table entry");
    end
    // Every LIVE CSR granted at the FU owns a table entry — the
    // dispatch-time allocation makes the admission-order inversion
    // structurally impossible (tab_d read: post-sweep, post-alloc, so a
    // same-cycle consumer is still covered). A grant whose owner slot
    // died between dispatch and presentation is exempt: the liveness
    // sweep freed its entry and the dead op's result is dropped.
    logic [DEPTH-1:0] fu_entry;
    for (genvar i = 0; i < DEPTH; i++) begin : gen_fu_entry
      assign fu_entry[i] = tab_d[i].valid &&
                           (tab_d[i].tid == fu_data_i.trans_id);
    end
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      csr_valid_i |-> (|fu_entry) || flush_i ||
                      !sb_live_i[fu_data_i.trans_id] ||
                      cancelled_mask_i[fu_data_i.trans_id])
    else $error("csr_buffer: live CSR granted at FU with no table entry");
`ifndef G6LC_MUT_CSRTAB_LEAK
`ifndef G6LC_MUT_CSRTAB_IRO_ALLOC
    // r35 T1 equivalence (item: csr_buffer alloc): the serial in-place
    // lane scan over the swept table plus the per-entry predicate credit
    // sum — the pre-rewrite forms — recomputed as the reference every
    // cycle and compared against the live parallel-pick implementation.
    csr_ent_t ref_tab[DEPTH];
    logic [NP-1:0] ref_alloc;
    int unsigned ref_free;
    always_comb begin
      ref_tab   = tab_q;
      ref_alloc = '0;
      ref_free  = 0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (ref_tab[i].valid && !sb_live_i[ref_tab[i].tid])
          ref_tab[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (ref_tab[i].valid && cancelled_mask_i[ref_tab[i].tid])
          ref_tab[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (csr_commit_i && ref_tab[i].valid &&
            (ref_tab[i].tid == csr_commit_tid_i))
          ref_tab[i].valid = 1'b0;
      for (int unsigned p = 0; p < NP; p++)
        for (int unsigned i = 0; i < DEPTH; i++)
          if (alloc_ok[p] && !ref_alloc[p] && !ref_tab[i].valid) begin
            ref_tab[i].valid       = 1'b1;
            ref_tab[i].tid         = disp_tid_i[p];
            ref_tab[i].csr_address = disp_addr_i[p];
            ref_alloc[p]           = 1'b1;
          end
      if (flush_i)
        for (int unsigned i = 0; i < DEPTH; i++) ref_tab[i].valid = 1'b0;
      for (int unsigned i = 0; i < DEPTH; i++)
        if (!tab_q[i].valid
            || !sb_live_i[tab_q[i].tid]
            || cancelled_mask_i[tab_q[i].tid]
            || (csr_commit_i && (tab_q[i].tid == csr_commit_tid_i)))
          ref_free++;
    end
    int unsigned t1_csra_n = 0;
    always_ff @(posedge clk_i) begin : p_t1_csra_eq
      if (rst_ni) begin
        t1_csra_n <= t1_csra_n + 1;
`ifndef G6LC_MUT_T1_CSRALLOC
        g6lc_t1_csra_eq: assert (tab_d === ref_tab &&
                                 csr_credit_o === CREDIT_W'(ref_free))
          else $error("csr_buffer: equiv alloc");
`endif
      end
    end
    final begin
      if ($test$plusargs("equiv_report"))
        $display("[equiv] csr_buffer alloc: checked=%0d", t1_csra_n);
    end
`endif
`endif
`ifndef G6LC_MUT_CSRTAB_LEAK
    // A cancelled dispatch strobe allocates nothing — count it (not an
    // error). Under the IRO-alloc mutation disp_* is inert and the count
    // stays zero.
    longint unsigned ct_cancel_arrivals;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) ct_cancel_arrivals <= '0;
      else begin
        for (int unsigned p = 0; p < NP; p++)
          if (disp_valid_i[p] && !alloc_ok[p]) begin
            ct_cancel_arrivals <= ct_cancel_arrivals + 1;
            if (csrtab_trace)
              $display("[csrtab] cyc=%0d cancelled-dispatch ignored lane=%0d tid=%0d addr=%h (total=%0d)",
                       ct_cyc, p, disp_tid_i[p], disp_addr_i[p],
                       ct_cancel_arrivals + 1);
          end
      end
    end
    // Table identity: every valid entry has a live owner slot, and no two
    // entries can hold the same trans_id.
    for (genvar i = 0; i < DEPTH; i++) begin : gen_live_sva
      assert property (@(posedge clk_i) disable iff (!rst_ni)
        tab_q[i].valid |-> sb_live_i[tab_q[i].tid])
      else $error("csr_buffer: table entry with dead owner slot");
    end
    always_ff @(posedge clk_i) begin
      if (rst_ni) begin
        for (int unsigned i = 0; i < DEPTH; i++)
          for (int unsigned j = i + 1; j < DEPTH; j++)
            if (tab_q[i].valid && tab_q[j].valid && (tab_q[i].tid == tab_q[j].tid))
              $error("csr_buffer: duplicate tid %0d in table", tab_q[i].tid);
      end
    end
`endif
    // Prints every dispatch alloc/FU grant/release/cancel-sweep/flush so a
    // leaked entry can be attributed to an unqualified cancelled strobe vs
    // a miscounted credit.
    always_ff @(posedge clk_i) begin
      if (rst_ni && csrtab_trace) begin
        for (int unsigned p = 0; p < NP; p++)
          if (disp_valid_i[p])
            $display("[csrtab] cyc=%0d disp_alloc lane=%0d tid=%0d addr=%h ent=%0d cmask=%b allocated=%b dropped=%b free=%0d tab={%b,%b}",
                     ct_cyc, p, disp_tid_i[p], disp_addr_i[p], alloc_ent[p],
                     cancelled_mask_i[disp_tid_i[p]],
                     allocated[p], alloc_dropped, free_count,
                     tab_q[0].valid, tab_q[1].valid);
        if (csr_valid_i)
          $display("[csrtab] cyc=%0d fu_grant tid=%0d entry=%b tab={%b,%b}",
                   ct_cyc, fu_data_i.trans_id, |fu_entry,
                   tab_q[0].valid, tab_q[1].valid);
        if (csr_commit_i)
          $display("[csrtab] cyc=%0d release tid=%0d hit=%b tab={%b,%b}",
                   ct_cyc, csr_commit_tid_i, commit_hit,
                   tab_q[0].valid, tab_q[1].valid);
        for (int unsigned i = 0; i < DEPTH; i++)
          if (tab_q[i].valid && cancelled_mask_i[tab_q[i].tid])
            $display("[csrtab] cyc=%0d cancel_sweep ent=%0d tid=%0d addr=%h",
                     ct_cyc, i, tab_q[i].tid, tab_q[i].csr_address);
        if (flush_i)
          $display("[csrtab] cyc=%0d flush tab={%b,%b}",
                   ct_cyc, tab_q[0].valid, tab_q[1].valid);
      end
    end
    //pragma translate_on
  end

  // sequential process
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (~rst_ni) begin
      for (int unsigned i = 0; i < DEPTH; i++) tab_q[i] <= csr_ent_t'('0);
    end else begin
      tab_q <= tab_d;
    end
  end

  // HypCfg currently only documents the seam (the OoO staging is
  // structural); disp_* is in-order-unused.
  logic _unused_hyp;
  assign _unused_hyp = &{1'b0, HypCfg.WbReserve} | (|sb_live_i) |
                       (|disp_valid_i) | (|disp_tid_i) | (|disp_addr_i);

endmodule
