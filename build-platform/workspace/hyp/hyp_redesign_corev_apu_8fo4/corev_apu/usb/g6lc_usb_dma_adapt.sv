// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB xHCI DMA protocol adapter (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates % NumCtrl modulo in arbiter and RR pointer update using masked
// prefix-OR round-robin + comparator wrap, precomputes cur_addr_hi_q = addr+8
// at capture, and isolates 4 always_ff domains (H-PT1 / H-PT2 / H-RL3).

module g6lc_usb_dma_adapt #(
    parameter integer NumCtrl = 1
) (
    input  logic                   clk_i,
    input  logic                   rst_ni,

    input  logic [NumCtrl-1:0]     creq_valid_i,
    output logic [NumCtrl-1:0]     creq_ready_o,
    input  logic [NumCtrl-1:0]     creq_write_i,
    input  logic [NumCtrl*64-1:0]  creq_addr_i,
    input  logic [NumCtrl*128-1:0] creq_wdata_i,
    output logic [NumCtrl-1:0]     crsp_valid_o,
    output logic [NumCtrl*128-1:0] crsp_rdata_o,

    output logic                   dma_req_o,
    input  logic                   dma_gnt_i,
    output logic                   dma_we_o,
    output logic [63:0]            dma_addr_o,
    output logic [63:0]            dma_wdata_o,
    output logic [7:0]             dma_be_o,
    input  logic                   dma_rvalid_i,
    input  logic [63:0]            dma_rdata_i
);

  localparam integer CW = (NumCtrl <= 2) ? 1 : $clog2(NumCtrl);

  typedef enum logic [2:0] {A_IDLE, A_LO_REQ, A_LO_RSP, A_HI_REQ, A_HI_RSP, A_DONE} ast_e;
  ast_e st_q;

  logic [CW-1:0]      cur_q;
  logic [NumCtrl-1:0] cur_oh_q;
  logic               cur_write_q;
  logic [63:0]        cur_addr_q;
  logic [63:0]        cur_addr_hi_q;
  logic [127:0]       cur_wdata_q;
  logic [63:0]        lo_rdata_q;
  logic [63:0]        hi_rdata_q;
  logic [CW-1:0]      rr_ptr_q;

  // Modulo-free masked prefix-OR round-robin arbiter
  logic [NumCtrl-1:0] mask_ge, req_hi, pfx_hi, oh_hi, pfx_lo, oh_lo;
  for (genvar ga = 0; ga < NumCtrl; ga++) begin : gen_rr_arb
    assign mask_ge[ga] = (CW'(ga) >= rr_ptr_q);
    assign req_hi[ga]  = creq_valid_i[ga] && mask_ge[ga];
    if (ga == 0) begin : gen_a0
      assign pfx_hi[0] = req_hi[0];
      assign oh_hi[0]  = req_hi[0];
      assign pfx_lo[0] = creq_valid_i[0];
      assign oh_lo[0]  = creq_valid_i[0];
    end else begin : gen_an
      assign pfx_hi[ga] = pfx_hi[ga-1] | req_hi[ga];
      assign oh_hi[ga]  = req_hi[ga] & ~pfx_hi[ga-1];
      assign pfx_lo[ga] = pfx_lo[ga-1] | creq_valid_i[ga];
      assign oh_lo[ga]  = creq_valid_i[ga] & ~pfx_lo[ga-1];
    end
  end
  wire [NumCtrl-1:0] arb_oh   = (|req_hi) ? oh_hi : oh_lo;
  wire [NumCtrl-1:0] grant_oh = (st_q == A_IDLE) ? arb_oh : cur_oh_q;

  // Constant-index one-hot selection (no dynamic *64 / *128 indexing)
  logic [CW-1:0] sel_idx;
  logic          sel_write;
  logic [63:0]   sel_addr;
  logic [127:0]  sel_wdata;
  always_comb begin
    sel_idx   = '0;
    sel_write = 1'b0;
    sel_addr  = 64'd0;
    sel_wdata = 128'd0;
    for (int ci = 0; ci < NumCtrl; ci++) begin
      if (arb_oh[ci]) begin
        sel_idx   = sel_idx   | CW'(ci);
        sel_write = sel_write | creq_write_i[ci];
        sel_addr  = sel_addr  | creq_addr_i[ci*64 +: 64];
        sel_wdata = sel_wdata | creq_wdata_i[ci*128 +: 128];
      end
    end
  end

  wire in_hi = (st_q == A_HI_REQ) || (st_q == A_HI_RSP);
  assign dma_req_o   = (st_q == A_LO_REQ) || (st_q == A_HI_REQ);
  assign dma_we_o    = cur_write_q;
  assign dma_addr_o  = in_hi ? cur_addr_hi_q : cur_addr_q;
  assign dma_wdata_o = in_hi ? cur_wdata_q[127:64] : cur_wdata_q[63:0];
  assign dma_be_o    = 8'hFF;

  wire ev_cap  = (st_q == A_IDLE)   && (|arb_oh);
  wire ev_lo   = (st_q == A_LO_RSP) && dma_rvalid_i;
  wire ev_hi   = (st_q == A_HI_RSP) && dma_rvalid_i;
  wire ev_done = (st_q == A_DONE);

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= A_IDLE;
    end else begin
      unique case (st_q)
        A_IDLE:   if (|arb_oh)     st_q <= A_LO_REQ;
        A_LO_REQ: if (dma_gnt_i)   st_q <= A_LO_RSP;
        A_LO_RSP: if (dma_rvalid_i) st_q <= A_HI_REQ;
        A_HI_REQ: if (dma_gnt_i)   st_q <= A_HI_RSP;
        A_HI_RSP: if (dma_rvalid_i) st_q <= A_DONE;
        A_DONE:   st_q <= A_IDLE;
        default:  st_q <= A_IDLE;
      endcase
    end
  end

  // Domain 2: Write-once granted request capture
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req
    if (!rst_ni) begin
      cur_q         <= '0;
      cur_oh_q      <= '0;
      cur_write_q   <= 1'b0;
      cur_addr_q    <= 64'd0;
      cur_addr_hi_q <= 64'd0;
      cur_wdata_q   <= 128'd0;
    end else if (ev_cap) begin
      cur_q         <= sel_idx;
      cur_oh_q      <= arb_oh;
      cur_write_q   <= sel_write;
      cur_addr_q    <= sel_addr;
      cur_addr_hi_q <= sel_addr + 64'd8;
      cur_wdata_q   <= sel_wdata;
    end
  end

  // Domain 3: Read data reassembly
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rdata
    if (!rst_ni) begin
      lo_rdata_q <= 64'd0;
      hi_rdata_q <= 64'd0;
    end else begin
      if (ev_lo) lo_rdata_q <= dma_rdata_i;
      if (ev_hi) hi_rdata_q <= dma_rdata_i;
    end
  end

  // Domain 4: Round-robin pointer (comparator wrap, 0 modulo)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rr
    if (!rst_ni) begin
      rr_ptr_q <= '0;
    end else if (ev_done) begin
      rr_ptr_q <= (cur_q == CW'(NumCtrl - 1)) ? '0 : (cur_q + CW'(1));
    end
  end

  for (genvar gc = 0; gc < NumCtrl; gc++) begin : g_rsp
    assign creq_ready_o[gc] = grant_oh[gc];
    assign crsp_valid_o[gc] = (st_q == A_DONE) && cur_oh_q[gc];
    assign crsp_rdata_o[gc*128 +: 128] = {hi_rdata_q, lo_rdata_q};
  end

endmodule
