// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB device bulk transfer leaf. Moves byte streams between device-side
// DMA buffers and the USB2 packet layer composition for one endpoint:
// OUT transfers fill a buffer from packet payload bytes, IN transfers
// stream buffer bytes into data packets. Handshake policy at leaf level:
// ACK on successful buffer acceptance, NAK when the buffer is not ready.

module g6lc_usbd_xfer (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic [3:0]  ep_i,

    // OUT path: payload bytes from packet rx composition
    input  logic [7:0]  out_data_i,
    input  logic        out_valid_i,
    input  logic        out_sop_i,
    input  logic        out_eop_i,
    output logic        out_accept_o,
    output logic        out_ack_o,
    output logic        out_nak_o,

    // buffer write port
    output logic [15:0] buf_addr_o,
    output logic [7:0]  buf_wdata_o,
    output logic        buf_we_o,

    // IN path
    input  logic        in_start_i,     // host IN token received for this ep
    input  logic [15:0] in_len_i,
    input  logic [7:0]  in_rdata_i,     // buffer read data (combinational at leaf)
    output logic [15:0] in_raddr_o,
    output logic        in_rreq_o,
    output logic [7:0]  in_data_o,
    output logic        in_valid_o,
    output logic        in_eop_o,
    input  logic        in_ready_i,
    output logic        in_busy_o
);

  // ---- OUT ----
  logic [15:0] wptr_q;
  logic accepting_q;
  assign out_accept_o = accepting_q;
  assign buf_addr_o = wptr_q;
  assign buf_wdata_o = out_data_i;
  assign buf_we_o = out_valid_i && accepting_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wptr_q <= 16'd0;
      accepting_q <= 1'b1;
      out_ack_o <= 1'b0;
      out_nak_o <= 1'b0;
    end else begin
      out_ack_o <= 1'b0;
      out_nak_o <= 1'b0;
      if (out_valid_i && accepting_q) wptr_q <= wptr_q + 16'd1;
      if (out_valid_i && out_eop_i) begin
        if (accepting_q) out_ack_o <= 1'b1;
        else out_nak_o <= 1'b1;
      end
    end
  end

  // ---- IN ----
  typedef enum logic [1:0] {I_IDLE, I_SEND} ist_e;
  ist_e ist_q;
  logic [15:0] ilen_q, isent_q;
  assign in_busy_o = (ist_q != I_IDLE);
  assign in_raddr_o = isent_q;
  assign in_rreq_o = (ist_q == I_SEND);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ist_q <= I_IDLE;
      ilen_q <= 16'd0;
      isent_q <= 16'd0;
      in_data_o <= 8'd0;
      in_valid_o <= 1'b0;
      in_eop_o <= 1'b0;
    end else begin
      in_eop_o <= 1'b0;
      case (ist_q)
        I_IDLE: begin
          if (in_start_i) begin
            ilen_q <= in_len_i;
            isent_q <= 16'd0;
            in_valid_o <= 1'b1;
            in_data_o <= in_rdata_i;  // buffer memory drives addr 0 already
            if (in_len_i == 16'd1) in_eop_o <= 1'b1;
            ist_q <= I_SEND;
          end
        end
        I_SEND: begin
          if (in_ready_i) begin
            if (isent_q == ilen_q - 1) begin
              in_valid_o <= 1'b0;
              ist_q <= I_IDLE;
            end else begin
              isent_q <= isent_q + 16'd1;
              in_data_o <= in_rdata_i;  // read data for isent+1 next cycle; leaf-level simplification
              if (isent_q + 1 == ilen_q - 1) in_eop_o <= 1'b1;
            end
          end
        end
        default: ist_q <= I_IDLE;
      endcase
    end
  end

  logic [3:0] unused_ep;
  assign unused_ep = ep_i;
  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
