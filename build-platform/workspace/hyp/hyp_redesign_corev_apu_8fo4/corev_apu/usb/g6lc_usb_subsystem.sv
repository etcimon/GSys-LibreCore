// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB host subsystem integration wrapper (hyp8 8-FO4 redesign: Rank-0 exact).
// Uses constant-index one-hot slot decode + registered rsp_oh_q (eliminating
// runtime slot comparators in always_ff) and splits slot/response domains.

module g6lc_usb_subsystem #(
    parameter integer NumCtrl = 1,
    parameter integer MAX_SLOTS = 8,
    parameter integer MAX_PORTS = 4,
    parameter integer MAX_INTRS = 4
) (
    input  logic                         clk_i,
    input  logic                         rst_ni,
    input  logic                         test_en_i,

    input  logic                         req_i,
    input  logic                         we_i,
    input  logic [15:0]                  addr_i,
    input  logic [31:0]                  wdata_i,
    output logic [31:0]                  rdata_o,
    output logic                         rvalid_o,
    output logic                         error_o,

    output logic [NumCtrl-1:0]           irq_o,

    output logic [NumCtrl-1:0]           mem_req_valid_o,
    input  logic [NumCtrl-1:0]           mem_req_ready_i,
    output logic [NumCtrl-1:0]           mem_req_write_o,
    output logic [NumCtrl*64-1:0]        mem_addr_o,
    output logic [NumCtrl*128-1:0]       mem_wdata_o,
    input  logic [NumCtrl-1:0]           mem_rsp_valid_i,
    input  logic [NumCtrl*128-1:0]       mem_rdata_i,

    input  logic [NumCtrl*MAX_PORTS-1:0] port_connected_i,
    input  logic [NumCtrl*MAX_PORTS-1:0] port_ls_mode_i,
    output logic [NumCtrl*MAX_PORTS-1:0] port_reset_o,
    output logic [NumCtrl*MAX_PORTS-1:0] port_enabled_o
);

  localparam integer StrideBits = 14;
  wire [1:0] slot = addr_i[15:StrideBits];

  logic [NumCtrl-1:0] slot_oh, rsp_oh_q;
  logic [NumCtrl-1:0] creq, crvld;
  logic [31:0]        crdata [NumCtrl];

  for (genvar gc = 0; gc < NumCtrl; gc++) begin : g_ctrl
    assign slot_oh[gc] = (slot == 2'(gc));
    assign creq[gc]    = req_i && slot_oh[gc];

    g6lc_xhci #(
      .MAX_SLOTS(MAX_SLOTS), .MAX_PORTS(MAX_PORTS), .MAX_INTRS(MAX_INTRS)
    ) ctrl (
      .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
      .req_i(creq[gc]), .we_i(we_i), .addr_i(addr_i[13:0]), .wdata_i(wdata_i),
      .rdata_o(crdata[gc]), .rvalid_o(crvld[gc]),
      .mem_req_valid_o(mem_req_valid_o[gc]), .mem_req_ready_i(mem_req_ready_i[gc]),
      .mem_req_write_o(mem_req_write_o[gc]),
      .mem_addr_o(mem_addr_o[gc*64 +: 64]),
      .mem_wdata_o(mem_wdata_o[gc*128 +: 128]),
      .mem_rsp_valid_i(mem_rsp_valid_i[gc]),
      .mem_rdata_i(mem_rdata_i[gc*128 +: 128]),
      .irq_o(irq_o[gc]),
      .port_connected_i(port_connected_i[gc*MAX_PORTS +: MAX_PORTS]),
      .port_ls_mode_i(port_ls_mode_i[gc*MAX_PORTS +: MAX_PORTS]),
      .port_reset_o(port_reset_o[gc*MAX_PORTS +: MAX_PORTS]),
      .port_enabled_o(port_enabled_o[gc*MAX_PORTS +: MAX_PORTS])
    );
  end

  wire slot_valid = |slot_oh;
  wire [NumCtrl-1:0] rsp_hit_v = crvld & rsp_oh_q;
  wire rsp_hit    = |rsp_hit_v;
  wire req_bad    = req_i && !slot_valid;

  // Genvar per-bit OR gather + per-byte `slot_valid` select (replaces A98 loop -> <=7.5 FO4!)
  logic [31:0] rd_gather, rd_comb;
  for (genvar b = 0; b < 32; b++) begin : gen_usb_rd_col
    logic [NumCtrl-1:0] col;
    for (genvar c = 0; c < NumCtrl; c++) begin : gen_c
      assign col[c] = slot_oh[c] & crdata[c][b];
    end
    assign rd_gather[b] = |col;
  end
  localparam logic [31:0] DEAD_WORD = 32'hDEAD_DEAD;
  for (genvar b = 0; b < 4; b++) begin : gen_usb_rd_b
    logic sv_b;
    assign sv_b = slot_valid;
    assign rd_comb[b*8 +: 8] = sv_b ? rd_gather[b*8 +: 8] : DEAD_WORD[b*8 +: 8];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_slot
    if (!rst_ni)     rsp_oh_q <= '0;
    else if (req_i)  rsp_oh_q <= slot_oh;
  end

  logic rvld_q, err_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp
    if (!rst_ni) begin
      rvld_q <= 1'b0;
      err_q  <= 1'b0;
    end else begin
      err_q  <= req_bad;
      rvld_q <= req_bad || rsp_hit;
    end
  end

  assign rdata_o  = rd_comb;
  assign rvalid_o = rvld_q;
  assign error_o  = err_q;

endmodule
