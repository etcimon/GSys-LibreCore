// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB device register file leaf, DWC3-device-class subset. Implements the
// device-mode register semantics a stock Linux dwc3 driver observes:
// device control (run/stop, connect), device status (attach, configured
// state reflection), device address programming after SetAddress, and
// endpoint-enable bits. Sized as a leaf: one control endpoint plus a
// parameterized count of bulk endpoints.

module g6lc_usbd_regs #(
    parameter integer NUM_EPS = 4   // bulk/interrupt endpoints beyond ep0
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [7:0]  reg_addr_i,
    input  logic [31:0] reg_wdata_i,
    input  logic        reg_we_i,
    input  logic        reg_valid_i,
    output logic [31:0] reg_rdata_o,

    output logic        run_stop_o,
    output logic        connect_o,
    output logic [6:0]  dev_addr_o,
    output logic [NUM_EPS:0] ep_enable_o,  // bit0=ep0 always available
    input  logic        attach_i,
    input  logic        set_addr_i,        // ep0 leaf decoded SetAddress
    input  logic [6:0]  set_addr_val_i,
    input  logic        configured_i       // ep0 leaf saw SetConfiguration
);

  logic [31:0] dctl_q;
  logic [NUM_EPS:0] epen_q;
  logic [6:0] addr_q;

  assign run_stop_o = dctl_q[0];
  assign connect_o = dctl_q[1];
  assign dev_addr_o = addr_q;
  assign ep_enable_o = epen_q | {{NUM_EPS{1'b0}}, 1'b1};  // ep0 always on

  always_comb begin
    reg_rdata_o = 32'd0;
    case (reg_addr_i)
      8'h00: reg_rdata_o = dctl_q;
      8'h04: reg_rdata_o = {16'd0, 6'd0, configured_i, 1'b0, attach_i, 5'd0, addr_q};
      8'h08: reg_rdata_o = {{(32-NUM_EPS-1){1'b0}}, epen_q};
      default: reg_rdata_o = 32'd0;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dctl_q <= 32'd0;
      epen_q <= '0;
      addr_q <= 7'd0;
    end else begin
      if (reg_valid_i && reg_we_i) begin
        case (reg_addr_i)
          8'h00: dctl_q <= reg_wdata_i;
          8'h08: epen_q <= reg_wdata_i[NUM_EPS:0];
          default: ;
        endcase
      end
      if (set_addr_i) addr_q <= set_addr_val_i;
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
