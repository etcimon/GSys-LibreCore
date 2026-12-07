// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI PORTSC leaf: port status and control register semantics per the
// public xHCI spec, wrapping a per-port link partner. Current-connect
// status (CCS), port-enabled/disabled (PED), port-reset (PR) control with
// the warm/cold distinctions collapsed at leaf level, and the status-change
// bits (CSC/PEC/PRC) which are write-1-to-clear. Speed is reported from the
// link side. This is the register-facing shell around g6lc_usb2_link or a
// USB3 link instance.

module g6lc_xhci_portsc (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // link-side status
    input  logic        link_connected_i,
    input  logic        link_enabled_i,
    input  logic        link_change_i,   // any state-change pulse from link
    input  logic [3:0]  link_speed_i,

    // register access (single 32-bit PORTSC word per port)
    input  logic        reg_we_i,
    input  logic [31:0] reg_wdata_i,
    output logic [31:0] reg_rdata_o,

    // control out to link
    output logic        port_reset_o,
    output logic        port_enable_o,
    output logic        change_flag_o    // any change bit set (for interrupt)
);

  // PORTSC bits (subset per spec): 0 CCS, 1 PED, 3 OCA(0), 4 PR, 5-8 PLS,
  // 9 PP, 10-13 speed, 17 CSC, 18 PEC, 21 PRC -- write-1-clear change bits.
  logic csc_q, pec_q, prc_q;

  // bits: 0 CCS, 1 PED, [13:10] speed, 17 CSC, 18 PEC, 21 PRC
  assign reg_rdata_o = {8'd0, 1'b0, 1'b0, prc_q, 2'b00, pec_q, csc_q,
      1'b0, 2'b00, link_speed_i, 1'b0, 4'd0,
      1'b0, 1'b0, 1'b0, link_enabled_i, link_connected_i};

  // control outputs decoded from writes
  assign port_reset_o = reg_we_i & reg_wdata_i[4];
  assign port_enable_o = 1'b1;

  logic change_seen;
  assign change_seen = csc_q | pec_q | prc_q;
  assign change_flag_o = change_seen;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      csc_q <= 1'b0;
      pec_q <= 1'b0;
      prc_q <= 1'b0;
    end else begin
      // set on link events
      if (link_change_i) begin
        csc_q <= 1'b1;
        if (link_enabled_i) pec_q <= 1'b1;
      end
      if (port_reset_o) prc_q <= 1'b1;
      // write-1-clear
      if (reg_we_i) begin
        if (reg_wdata_i[17]) csc_q <= 1'b0;
        if (reg_wdata_i[18]) pec_q <= 1'b0;
        if (reg_wdata_i[21]) prc_q <= 1'b0;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
