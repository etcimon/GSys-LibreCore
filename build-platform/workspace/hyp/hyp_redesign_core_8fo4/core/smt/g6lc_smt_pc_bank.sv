// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U6.1 dual (N-way) PC bank for coarse-grain SMT.
//
// Holds one NPC per hart. On a thread switch the outgoing hart's live NPC is
// saved and the incoming hart's banked NPC is restored to the frontend.
// When NrHarts==1 this is a pure wire-through (identity).

module g6lc_smt_pc_bank
  import config_pkg::*;
#(
    parameter config_pkg::g6lc_cfg_t G6LCCfg = config_pkg::g6lc_cfg_empty
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [G6LCCfg.VLEN-1:0] boot_addr_i,
    // Live NPC from frontend (belongs to previous/active hart on switch cycle)
    input  logic [G6LCCfg.VLEN-1:0] npc_live_i,
    input  logic npc_live_valid_i,
    input logic redirect_valid_i,
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] redirect_hart_i,
    input logic [G6LCCfg.VLEN-1:0] redirect_pc_i,
    // T6b-2a: second redirect write — the peer-hart restart on a full flush
    // (or an inactive hart's mispredict) lands here so the faulting hart's
    // own commit-side redirect on the primary port is not lost. The two ports
    // always target different harts by construction; constant-0 when
    // SmtDrainedHandoff or NrHarts==1.
    input logic redirect2_valid_i,
    input logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] redirect2_hart_i,
    input logic [G6LCCfg.VLEN-1:0] redirect2_pc_i,
    input logic [G6LCCfg.NrCommitPorts-1:0] retire_valid_i,
    input logic [G6LCCfg.NrCommitPorts-1:0][$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] retire_hart_i,
    input logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.VLEN-1:0] retire_pc_i,
    // Thread select
    input  logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] active_hart_i,
    input  logic switch_i,
    // I4bi: when set, snapshot npc_alt_i for the outgoing hart (cookie+size)
    // instead of fetch-ahead npc_live. Unused when NrHarts==1.
    input  logic npc_alt_valid_i,
    input  logic [G6LCCfg.VLEN-1:0] npc_alt_i,
    // Restored NPC for the newly active hart (valid when restore_o)
    output logic [G6LCCfg.VLEN-1:0] npc_restore_o,
    output logic restore_o,
    output logic [$clog2(G6LCCfg.NrHarts > 1 ? G6LCCfg.NrHarts : 2)-1:0] outgoing_hart_o
);

  localparam int unsigned NH    = (G6LCCfg.NrHarts < 1) ? 1 : G6LCCfg.NrHarts;
  localparam int unsigned HID_W = (NH <= 1) ? 1 : $clog2(NH);

  if (NH <= 1) begin : gen_single
    assign npc_restore_o = '0;
    assign restore_o     = 1'b0;
    assign outgoing_hart_o = '0;
    logic _unused_alt;
    assign _unused_alt = npc_alt_valid_i | (|npc_alt_i) | redirect_valid_i |
        (|redirect_hart_i) | (|redirect_pc_i) | redirect2_valid_i |
        (|redirect2_hart_i) | (|redirect2_pc_i) | (|retire_valid_i) |
        (|retire_hart_i) | (|retire_pc_i) | npc_live_valid_i | (|npc_live_i) |
        switch_i | active_hart_i[0];
  end else begin : gen_banked
    logic [NH-1:0][G6LCCfg.VLEN-1:0] npc_bank_q;
    logic [HID_W-1:0] prev_hart_q;
    assign outgoing_hart_o = prev_hart_q;

    // Static per-hart genvar PC bank update + 4x16b chunked |npc_alt_i (<15 FO4 vs 27.5 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_prev_h_ff
      if (!rst_ni) prev_hart_q <= '0;
      else         prev_hart_q <= active_hart_i;
    end
    wire [63:0] alt64 = 64'(npc_alt_i);
    wire alt_nz = ((|alt64[15:0]) | (|alt64[31:16])) | ((|alt64[47:32]) | (|alt64[63:48]));
    wire [63:0] live64 = 64'(npc_live_i);
    wire live_nz = ((|live64[15:0]) | (|live64[31:16])) | ((|live64[47:32]) | (|live64[63:48]));

    for (genvar gh = 0; gh < G6LCCfg.NrHarts; gh++) begin : gen_bank_h
      wire is_prev_h = (prev_hart_q == $bits(prev_hart_q)'(gh));
      wire is_red1_h = redirect_valid_i  && (redirect_hart_i  == $bits(redirect_hart_i)'(gh));
      wire is_red2_h = redirect2_valid_i && (redirect2_hart_i == $bits(redirect2_hart_i)'(gh));
      wire is_alt_h  = switch_i && npc_alt_valid_i && alt_nz && is_prev_h;
      wire [G6LCCfg.NrCommitPorts-1:0] ret_h, ret_win_h;
      for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_rh
        assign ret_h[p] = retire_valid_i[p] && (retire_hart_i[p] == $bits(retire_hart_i[0])'(gh));
      end
      for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_rw
        if (p == G6LCCfg.NrCommitPorts - 1) begin : gen_top
          assign ret_win_h[p] = ret_h[p];
        end else begin : gen_mid
          assign ret_win_h[p] = ret_h[p] & ~(|ret_h[G6LCCfg.NrCommitPorts-1:p+1]);
        end
      end
      wire [G6LCCfg.VLEN-1:0] ret_pc_h;
      for (genvar b = 0; b < G6LCCfg.VLEN; b++) begin : gen_rpb
        wire [G6LCCfg.NrCommitPorts-1:0] rcol;
        for (genvar p = 0; p < G6LCCfg.NrCommitPorts; p++) begin : gen_p
          assign rcol[p] = ret_win_h[p] & retire_pc_i[p][b];
        end
        assign ret_pc_h[b] = |rcol;
      end

`ifdef G6LC_FETCH_B
`ifdef G6LC_MUT_PCBANK_RETIRE_MIXED
      wire base_we_h = |ret_h;
      wire [G6LCCfg.VLEN-1:0] base_pc_h = ret_pc_h;
`else
      wire base_we_h = G6LCCfg.SmtDrainedHandoff ? (|ret_h) : (switch_i && npc_live_valid_i && is_prev_h);
      wire [G6LCCfg.VLEN-1:0] base_pc_h = G6LCCfg.SmtDrainedHandoff ? ret_pc_h : npc_live_i;
`endif
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bank_ff
        if (!rst_ni)        npc_bank_q[gh] <= boot_addr_i;
        else if (is_alt_h)  npc_bank_q[gh] <= npc_alt_i;
        else if (is_red2_h) npc_bank_q[gh] <= redirect2_pc_i;
        else if (is_red1_h) npc_bank_q[gh] <= redirect_pc_i;
        else if (base_we_h) npc_bank_q[gh] <= base_pc_h;
      end
`else
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bank_a_ff
        if (!rst_ni)                         npc_bank_q[gh] <= boot_addr_i;
        else if (is_alt_h)                   npc_bank_q[gh] <= npc_alt_i;
        else if (switch_i && live_nz && is_prev_h) npc_bank_q[gh] <= npc_live_i;
      end
`endif
    end

    // Combinational restore target for the cycle of the switch (new active).
    assign restore_o = switch_i;
`ifdef G6LC_FETCH_B
    assign npc_restore_o = npc_bank_q[active_hart_i];
`ifndef G6LC_MUT_PCBANK_RETIRE_MIXED
    // Whichever authority is inactive under this handoff mode still has its
    // ports wired (constant consumers in g6lc_core.sv); keep lint quiet.
    logic _unused_bank_src;
    assign _unused_bank_src = G6LCCfg.SmtDrainedHandoff
        ? (npc_live_valid_i | (|npc_live_i))
        : ((|retire_valid_i) | (|retire_hart_i) | (|retire_pc_i));
`endif
`else
    assign npc_restore_o = (|npc_bank_q[active_hart_i]) ? npc_bank_q[active_hart_i]
                                                        : boot_addr_i;
`endif
  end

endmodule
