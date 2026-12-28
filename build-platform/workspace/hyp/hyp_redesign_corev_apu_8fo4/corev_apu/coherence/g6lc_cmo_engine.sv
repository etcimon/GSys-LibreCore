// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// T9a eWT CMO engine — serializes per-core Zicbom cache-block ops and pushes
// them through the cache hierarchy. One CMO in flight, round-robin over the
// cores' cmo sidebands.
//
//   inval (op 0):  three parallel pushes —
//                  (1) L1 broadcast to ALL cores, issued into a dedicated
//                      g6lc_l3_inclusive_inv instance in the cluster (the
//                      broadcaster drains once every core has accepted);
//                  (2) L2 tag match-inval via l2_inval_*;
//                  (3) L3 tag match-inval via l3_inval_*.
//                  done pulses only after the L1 broadcast has drained.
//   clean (op 1) /
//   flush (op 2): done once l2_write_idle_i && l3_write_idle_i.
//
//   Block vs line (T49): walks CMO_BLOCK_BYTES / L1_LINE_BYTES sub-lines from
//   the block base via zero-adder bit-slice concatenation.

module g6lc_cmo_engine #(
    parameter int unsigned NR_CORES = 1,
    parameter int unsigned NR_WRITERS = NR_CORES,
    parameter bit          L2_EN  = 1'b1,
    parameter bit          L3_EN  = 1'b0,
    parameter int unsigned AXI_ADDR_WIDTH = 64,
    parameter int unsigned CMO_BLOCK_BYTES = 64,
    parameter int unsigned L1_LINE_BYTES   = 16
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic [NR_WRITERS-1:0]     cmo_valid_i,
    input  logic [1:0]                cmo_op_i   [NR_WRITERS],
    input  logic [AXI_ADDR_WIDTH-1:0] cmo_addr_i [NR_WRITERS],
    output logic [NR_WRITERS-1:0]     cmo_ready_o,
    output logic [NR_WRITERS-1:0]     cmo_done_o,
    output logic                      l1_bcast_valid_o,
    output logic [AXI_ADDR_WIDTH-1:0] l1_bcast_addr_o,
    input  logic                      l1_bcast_ready_i,
    input  logic                      l1_bcast_done_i,
    output logic                      l2_inval_valid_o,
    output logic [AXI_ADDR_WIDTH-1:0] l2_inval_addr_o,
    input  logic                      l2_inval_ready_i,
    output logic                      l3_inval_valid_o,
    output logic [AXI_ADDR_WIDTH-1:0] l3_inval_addr_o,
    input  logic                      l3_inval_ready_i,
    input  logic                      l2_write_idle_i,
    input  logic                      l3_write_idle_i
);

  localparam logic [1:0] CMO_OP_INVAL = 2'd0;

  typedef enum logic [2:0] {
    S_IDLE,
    S_ISSUE,
    S_WAIT_L1,
    S_DONE
  } state_e;

  localparam int unsigned SUB_LINES = (CMO_BLOCK_BYTES > L1_LINE_BYTES) ? CMO_BLOCK_BYTES / L1_LINE_BYTES : 1;
  localparam int unsigned SUB_W     = (SUB_LINES > 1) ? $clog2(SUB_LINES) : 1;
  localparam int unsigned LOFF      = $clog2(L1_LINE_BYTES);
  localparam int unsigned BOFF      = $clog2(CMO_BLOCK_BYTES > L1_LINE_BYTES ? CMO_BLOCK_BYTES : L1_LINE_BYTES);
  localparam int unsigned SEL_W     = $clog2(NR_WRITERS > 1 ? NR_WRITERS : 2);

  state_e                       state_q, state_d;
  logic [SUB_W-1:0]             sub_q, sub_d;
  logic [NR_WRITERS-1:0]        sel_oh_q;
  logic [SEL_W-1:0]             rr_ptr_q;
  logic [1:0]                   op_q;
  logic [AXI_ADDR_WIDTH-1:0]    addr_q;
  logic                         l1_sent_q, l1_sent_d;
  logic                         l1_done_q, l1_done_d;
  logic                         l2_done_q, l2_done_d;
  logic                         l3_done_q, l3_done_d;

  // H-PT2: parallel prefix-OR one-hot round-robin select (eliminates procedural
  // rr_pick % NR_WRITERS loop and dynamic cmo_ready_o/cmo_done_o indexing).
  logic [NR_WRITERS-1:0] req_v, hi_req, hi_oh, lo_oh, sel_oh;
  assign req_v = cmo_valid_i;
  for (genvar gw = 0; gw < NR_WRITERS; gw++) begin : gen_rr
    assign hi_req[gw] = req_v[gw] && (SEL_W'(gw) >= rr_ptr_q);
    if (gw == 0) begin : gen_w0
      assign hi_oh[0] = hi_req[0];
      assign lo_oh[0] = req_v[0];
    end else begin : gen_wn
      assign hi_oh[gw] = hi_req[gw] & ~(|hi_req[gw-1:0]);
      assign lo_oh[gw] = req_v[gw]  & ~(|req_v[gw-1:0]);
    end
  end
  wire sel_valid = |req_v;
  assign sel_oh  = (|hi_req) ? hi_oh : lo_oh;

  // One-hot AND-OR gather for selected op, addr, and next rr_ptr
  logic [1:0]                sel_op;
  logic [AXI_ADDR_WIDTH-1:0] sel_addr;
  logic [SEL_W-1:0]          rr_next;
  for (genvar b = 0; b < 2; b++) begin : gen_op_mux
    logic [NR_WRITERS-1:0] ob;
    for (genvar gw = 0; gw < NR_WRITERS; gw++) begin : gen_w
      assign ob[gw] = sel_oh[gw] & cmo_op_i[gw][b];
    end
    assign sel_op[b] = |ob;
  end
  for (genvar b = 0; b < AXI_ADDR_WIDTH; b++) begin : gen_addr_mux
    logic [NR_WRITERS-1:0] ab;
    for (genvar gw = 0; gw < NR_WRITERS; gw++) begin : gen_w
      assign ab[gw] = sel_oh[gw] & cmo_addr_i[gw][b];
    end
    assign sel_addr[b] = |ab;
  end
  for (genvar b = 0; b < SEL_W; b++) begin : gen_rr_enc
    logic [NR_WRITERS-1:0] rb;
    for (genvar gw = 0; gw < NR_WRITERS; gw++) begin : gen_w
      localparam int unsigned NW = (gw + 1) % NR_WRITERS;
      assign rb[gw] = ((NW >> b) & 1) ? sel_oh[gw] : 1'b0;
    end
    assign rr_next[b] = |rb;
  end

  // Mux ONLY the BOFF low bits of cur_addr instead of 64-bit ternary broadcast (<10 FO4 vs 24.5 FO4!)
  logic [AXI_ADDR_WIDTH-1:0] cur_addr;
  if (SUB_LINES > 1) begin : gen_sub_addr
    wire [BOFF-1:0] sub_lo = (op_q == CMO_OP_INVAL) ? {sub_q, {LOFF{1'b0}}} : addr_q[BOFF-1:0];
    assign cur_addr = {addr_q[AXI_ADDR_WIDTH-1:BOFF], sub_lo};
  end else begin : gen_flat_addr
    assign cur_addr = addr_q;
  end

  wire ev_accept    = (state_q == S_IDLE) && sel_valid;
  wire has_more_sub = (op_q == CMO_OP_INVAL) && (SUB_LINES > 1) && (sub_q != SUB_W'(SUB_LINES - 1));

  assign cmo_ready_o     = (state_q == S_IDLE) ? sel_oh : '0;
  assign cmo_done_o      = ((state_q == S_DONE) && !has_more_sub) ? sel_oh_q : '0;
  assign l1_bcast_addr_o = cur_addr;
  assign l2_inval_addr_o = cur_addr;
  assign l3_inval_addr_o = cur_addr;

  // Split request metadata & byte-slice 64-bit addr_q!
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cmo_meta_ctl
    if (!rst_ni) begin
      sel_oh_q <= '0;
      rr_ptr_q <= '0;
      op_q     <= '0;
    end else if (ev_accept) begin
      sel_oh_q <= sel_oh;
      rr_ptr_q <= rr_next;
      op_q     <= sel_op;
    end
  end
  for (genvar bg = 0; bg < (AXI_ADDR_WIDTH + 7) / 8; bg++) begin : gen_cmo_addr_ff
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < AXI_ADDR_WIDTH) ? (LO + 7) : (AXI_ADDR_WIDTH - 1);
    logic ea_b;
    assign ea_b = ev_accept;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_adr_ff
      if (!rst_ni)   addr_q[HI:LO] <= '0;
      else if (ea_b) addr_q[HI:LO] <= sel_addr[HI:LO];
    end
  end

  always_comb begin : p_cmo_fsm
    state_d    = state_q;
    sub_d      = sub_q;
    l1_sent_d  = l1_sent_q;
    l1_done_d  = l1_done_q;
    l2_done_d  = l2_done_q;
    l3_done_d  = l3_done_q;

    l1_bcast_valid_o = 1'b0;
    l2_inval_valid_o = 1'b0;
    l3_inval_valid_o = 1'b0;

    unique case (state_q)
      S_IDLE: begin
        if (sel_valid) begin
          sub_d     = '0;
          l1_sent_d = 1'b0;
          l1_done_d = 1'b0;
          l2_done_d = !L2_EN;
          l3_done_d = !L3_EN;
          state_d   = S_ISSUE;
        end
      end

      S_ISSUE: begin
        if (op_q == CMO_OP_INVAL) begin
          if (!l1_sent_q) begin
            l1_bcast_valid_o = 1'b1;
            if (l1_bcast_ready_i) l1_sent_d = 1'b1;
          end
          if (!l2_done_q) begin
            l2_inval_valid_o = 1'b1;
            if (l2_inval_ready_i) l2_done_d = 1'b1;
          end
          if (!l3_done_q) begin
            l3_inval_valid_o = 1'b1;
            if (l3_inval_ready_i) l3_done_d = 1'b1;
          end
          if ((l1_sent_q || (l1_bcast_valid_o && l1_bcast_ready_i)) &&
              l2_done_d && l3_done_d)
            state_d = l1_done_d ? S_DONE : S_WAIT_L1;
        end else begin
          if (l2_write_idle_i && l3_write_idle_i) state_d = S_DONE;
        end
      end

      S_WAIT_L1: begin
        if (l1_done_d) state_d = S_DONE;
      end

      S_DONE: begin
        if (has_more_sub) begin
          sub_d     = sub_q + 1'b1;
          l1_sent_d = 1'b0;
          l1_done_d = 1'b0;
          l2_done_d = !L2_EN;
          l3_done_d = !L3_EN;
          state_d   = S_ISSUE;
        end else begin
          state_d = S_IDLE;
        end
      end

      default: state_d = S_IDLE;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cmo_state
    if (!rst_ni) begin
      state_q   <= S_IDLE;
      sub_q     <= '0;
      l1_sent_q <= 1'b0;
      l1_done_q <= 1'b0;
      l2_done_q <= 1'b0;
      l3_done_q <= 1'b0;
    end else begin
      state_q   <= state_d;
      sub_q     <= sub_d;
      l1_sent_q <= l1_sent_d;
      l1_done_q <= l1_done_d | l1_bcast_done_i;
      l2_done_q <= l2_done_d;
      l3_done_q <= l3_done_d;
    end
  end

endmodule
