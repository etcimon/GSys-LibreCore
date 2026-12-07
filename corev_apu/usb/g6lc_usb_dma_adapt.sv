// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB xHCI DMA protocol adapter. The xHCI composition DMA port is a
// single-beat 128-bit valid/ready transport (ring/TRB/event access); the
// shared fabric master bridge (g6lc_net_dma_axi) speaks a 64-bit
// request/grant transport. This leaf splits each 128-bit controller beat
// into two consecutive 64-bit beats and reassembles read data, preserving
// the single-outstanding-transaction semantics of the leaf-level xHCI
// walker/interrupter. Multi-controller arbitration is round-robin with
// whole-transaction hold (a granted controller keeps the master until its
// beat pair completes).

module g6lc_usb_dma_adapt #(
    parameter integer NumCtrl = 1
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    // controller-side ports (flattened)
    input  logic [NumCtrl-1:0]     creq_valid_i,
    output logic [NumCtrl-1:0]     creq_ready_o,
    input  logic [NumCtrl-1:0]     creq_write_i,
    input  logic [NumCtrl*64-1:0]  creq_addr_i,
    input  logic [NumCtrl*128-1:0] creq_wdata_i,
    output logic [NumCtrl-1:0]     crsp_valid_o,
    output logic [NumCtrl*128-1:0] crsp_rdata_o,

    // master side toward g6lc_net_dma_axi
    output logic        dma_req_o,
    input  logic        dma_gnt_i,
    output logic        dma_we_o,
    output logic [63:0] dma_addr_o,
    output logic [63:0] dma_wdata_o,
    output logic [7:0]  dma_be_o,
    input  logic        dma_rvalid_i,
    input  logic [63:0] dma_rdata_i
);

  // dma_axi semantics: request fires on req&&gnt; completion is a later
  // dma_rvalid pulse for reads AND writes. Each half-beat is therefore
  // fire-then-wait.
  typedef enum logic [2:0] {A_IDLE, A_LO_REQ, A_LO_RSP, A_HI_REQ, A_HI_RSP, A_DONE} ast_e;
  ast_e st_q;

  logic [7:0]   cur_q;        // granted controller index
  logic         cur_write_q;
  logic [63:0]  cur_addr_q;
  logic [127:0] cur_wdata_q;
  logic [63:0]  lo_rdata_q;
  logic [63:0]  hi_rdata_q;
  logic [NumCtrl-1:0] grant_oh;

  // round-robin arbitration with whole-transaction hold
  logic [7:0] rr_ptr_q;
  wire [NumCtrl-1:0] reqs = creq_valid_i;

  always_comb begin
    grant_oh = '0;
    if (st_q == A_IDLE) begin
      for (int k = 0; k < NumCtrl; k++) begin
        int idx;
        idx = (rr_ptr_q + k) % NumCtrl;
        if (reqs[idx] && grant_oh == '0)
          grant_oh[idx] = 1'b1;
      end
    end else begin
      grant_oh[cur_q] = 1'b1;
    end
  end

  wire [7:0] grant_idx = (st_q == A_IDLE) ?
      (grant_oh[0] ? 8'd0 : 8'd0) : cur_q;  // single-controller fast path
  // general index extraction
  logic [7:0] gidx;
  always_comb begin
    gidx = cur_q;
    if (st_q == A_IDLE) begin
      gidx = 8'd0;
      for (int c = 0; c < NumCtrl; c++)
        if (grant_oh[c]) gidx = c[7:0];
    end
  end

  wire [63:0] sel_addr  = creq_addr_i[gidx*64 +: 64];
  wire [127:0] sel_wdata = creq_wdata_i[gidx*128 +: 128];

  wire in_hi = (st_q == A_HI_REQ) || (st_q == A_HI_RSP);
  assign dma_req_o   = (st_q == A_LO_REQ) || (st_q == A_HI_REQ);
  assign dma_we_o    = cur_write_q;
  assign dma_addr_o  = cur_addr_q + (in_hi ? 64'd8 : 64'd0);
  assign dma_wdata_o = in_hi ? cur_wdata_q[127:64] : cur_wdata_q[63:0];
  assign dma_be_o    = 8'hFF;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= A_IDLE;
      cur_q <= 8'd0;
      cur_write_q <= 1'b0;
      cur_addr_q <= 64'd0;
      cur_wdata_q <= 128'd0;
      lo_rdata_q <= 64'd0;
      hi_rdata_q <= 64'd0;
      rr_ptr_q <= 8'd0;
    end else begin
      case (st_q)
        A_IDLE: begin
          if (grant_oh != '0) begin
            cur_q <= gidx;
            cur_write_q <= creq_write_i[gidx];
            cur_addr_q <= sel_addr;
            cur_wdata_q <= sel_wdata;
            st_q <= A_LO_REQ;
          end
        end
        A_LO_REQ: if (dma_gnt_i) st_q <= A_LO_RSP;
        A_LO_RSP: begin
          if (dma_rvalid_i) begin
            lo_rdata_q <= dma_rdata_i;
            st_q <= A_HI_REQ;
          end
        end
        A_HI_REQ: if (dma_gnt_i) st_q <= A_HI_RSP;
        A_HI_RSP: begin
          if (dma_rvalid_i) begin
            hi_rdata_q <= dma_rdata_i;
            st_q <= A_DONE;
          end
        end
        A_DONE: begin
          st_q <= A_IDLE;
          rr_ptr_q <= (cur_q + 8'd1) % NumCtrl[7:0];
        end
        default: st_q <= A_IDLE;
      endcase
    end
  end

  // response routing: writes ack at DONE; reads assemble both halves
  genvar gc;
  generate
    for (gc = 0; gc < NumCtrl; gc++) begin : g_rsp
      assign creq_ready_o[gc] = (st_q == A_IDLE) && grant_oh[gc] ||
                                (st_q != A_IDLE) && cur_q == gc[7:0];
      assign crsp_valid_o[gc] = (st_q == A_DONE) && cur_q == gc[7:0];
      assign crsp_rdata_o[gc*128 +: 128] = {hi_rdata_q, lo_rdata_q};
    end
  endgenerate

  logic unused;
  assign unused = &{1'b0, grant_idx};

endmodule
