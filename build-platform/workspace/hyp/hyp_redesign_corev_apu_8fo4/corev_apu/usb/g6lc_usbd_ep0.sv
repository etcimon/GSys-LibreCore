// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB device endpoint-0 control state machine leaf. Implements the USB 2.0
// chapter-9 control transfer state machine semantics at the digital level:
// setup/data/status stages, standard-request decode for the enumeration
// minimum (GET_DESCRIPTOR, SET_ADDRESS, SET_CONFIGURATION), and stall
// behavior for unsupported requests. Packet-level IO crosses the byte seam
// shared with the USB2 packet receiver composition; the leaf operates on
// the 8-byte setup packet content.

module g6lc_usbd_ep0 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // setup packet byte stream (8 bytes)
    input  logic [7:0]  setup_data_i,
    input  logic        setup_valid_i,
    input  logic        setup_start_i,   // byte 0 of the 8
    output logic        setup_done_o,    // pulse after byte 7 processed

    // decoded standard request
    output logic        req_get_desc_o,
    output logic        req_set_addr_o,
    output logic        req_set_cfg_o,
    output logic [6:0]  addr_val_o,
    output logic        req_stall_o,

    // stage tracking
    output logic        in_data_stage_o,
    output logic        out_status_o
);

  typedef enum logic [1:0] {E0_IDLE, E0_SETUP, E0_DECODE} e0st_e;
  e0st_e st_q;
  logic [63:0] setup_q;
  logic [3:0] bcnt_q;

  // setup packet fields: 0 bmRequestType, 1 bRequest, 2-3 wValue, 4-5 wIndex, 6-7 wLength
  wire [7:0] bmreq = setup_q[7:0];
  wire [7:0] brequest = setup_q[15:8];
  wire [15:0] wvalue = setup_q[31:16];

  // bmRequestType bit7: 1=device-to-host (IN data stage)
  assign in_data_stage_o = bmreq[7] && (setup_q[63:48] != 16'd0);
  assign out_status_o = !bmreq[7];
  assign addr_val_o = wvalue[6:0];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= E0_IDLE;
      setup_q <= 64'd0;
      bcnt_q <= 4'd0;
      setup_done_o <= 1'b0;
      req_get_desc_o <= 1'b0;
      req_set_addr_o <= 1'b0;
      req_set_cfg_o <= 1'b0;
      req_stall_o <= 1'b0;
    end else begin
      setup_done_o <= 1'b0;
      req_get_desc_o <= 1'b0;
      req_set_addr_o <= 1'b0;
      req_set_cfg_o <= 1'b0;
      req_stall_o <= 1'b0;
      case (st_q)
        E0_IDLE: begin
          if (setup_valid_i && setup_start_i) begin
            setup_q[7:0] <= setup_data_i;
            bcnt_q <= 4'd1;
            st_q <= E0_SETUP;
          end
        end
        E0_SETUP: begin
          if (setup_valid_i) begin
            setup_q[8*bcnt_q +: 8] <= setup_data_i;
            if (bcnt_q == 4'd7) st_q <= E0_DECODE;
            bcnt_q <= bcnt_q + 4'd1;
          end
        end
        E0_DECODE: begin
          // standard device requests: 6 GET_DESCRIPTOR, 5 SET_ADDRESS, 9 SET_CONFIGURATION
          if (bmreq[6:0] == 7'h00 || bmreq[6:0] == 7'h40 || bmreq[7:5] == 3'b100) begin
            case (brequest)
              8'd6: req_get_desc_o <= 1'b1;
              8'd5: req_set_addr_o <= 1'b1;
              8'd9: req_set_cfg_o <= 1'b1;
              default: req_stall_o <= 1'b1;
            endcase
          end else begin
            req_stall_o <= 1'b1;
          end
          setup_done_o <= 1'b1;
          st_q <= E0_IDLE;
        end
        default: st_q <= E0_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
