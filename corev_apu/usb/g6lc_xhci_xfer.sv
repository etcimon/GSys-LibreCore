// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI transfer executor leaf. Walks one endpoint transfer ring (shared
// ring-walker instance per active endpoint at leaf level), interprets
// normal TRBs per the public spec: the TRB parameter field is the data
// buffer pointer and the status field carries the transfer length. Data
// movement to/from the USB packet engines crosses a simple byte stream
// seam here; the AXI DMA bridge is the integration wrapper's composition.
// Completion posts a transfer event TRB. Interrupt-on-completion (IOC,
// dword3 bit 5 of the TRB) gates event posting per the spec.

module g6lc_xhci_xfer (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        trb_valid_i,
    input  logic [127:0] trb_data_i,
    output logic        trb_advance_o,

    // byte-stream seam toward USB2 packet TX/RX composition
    output logic [7:0]  stream_data_o,
    output logic        stream_valid_o,
    output logic        stream_sop_o,
    output logic        stream_eop_o,
    input  logic        stream_ready_i,

    // buffer fetch port
    output logic [63:0] buf_addr_o,
    output logic        buf_req_o,
    input  logic [7:0]  buf_data_i,
    input  logic        buf_valid_i,

    output logic        xfer_done_o,
    output logic        evt_ioc_o,      // completion needs an event
    output logic        busy_o
);

  typedef enum logic [2:0] {X_IDLE, X_HDR, X_FETCH, X_STREAM, X_DONE} xst_e;
  xst_e st_q;
  logic [63:0] bufptr_q;
  logic [23:0] len_q;      // up to 64K-1 per normal TRB (17 bits); headroom
  logic ioc_q;
  logic [23:0] sent_q;

  assign trb_advance_o = (st_q == X_IDLE) && trb_valid_i;
  assign busy_o = (st_q != X_IDLE);
  assign buf_addr_o = bufptr_q + sent_q;
  assign buf_req_o = (st_q == X_FETCH);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      st_q <= X_IDLE;
      bufptr_q <= 64'd0;
      len_q <= 24'd0;
      ioc_q <= 1'b0;
      sent_q <= 24'd0;
      stream_data_o <= 8'd0;
      stream_valid_o <= 1'b0;
      stream_sop_o <= 1'b0;
      stream_eop_o <= 1'b0;
      xfer_done_o <= 1'b0;
      evt_ioc_o <= 1'b0;
    end else begin
      xfer_done_o <= 1'b0;
      stream_sop_o <= 1'b0;
      stream_eop_o <= 1'b0;
      case (st_q)
        X_IDLE: begin
          if (trb_valid_i) begin
            bufptr_q <= trb_data_i[63:0];   // parameter: buffer pointer
            len_q <= {8'd0, trb_data_i[87:72]}; // status[16:0]: xfer length, widened
            ioc_q <= trb_data_i[101];        // dword3 bit5 = IOC
            sent_q <= 24'd0;
            st_q <= X_FETCH;
            stream_valid_o <= 1'b0;
          end
        end
        X_FETCH: begin
          if (buf_valid_i) begin
            stream_data_o <= buf_data_i;
            stream_valid_o <= 1'b1;
            stream_sop_o <= (sent_q == 24'd0);
            stream_eop_o <= (sent_q == len_q - 1);
            st_q <= X_STREAM;
          end
        end
        X_STREAM: begin
          if (stream_ready_i) begin
            stream_valid_o <= 1'b0;
            if (sent_q == len_q - 1) begin
              st_q <= X_DONE;
            end else begin
              sent_q <= sent_q + 24'd1;
              st_q <= X_FETCH;
            end
          end
        end
        X_DONE: begin
          xfer_done_o <= 1'b1;
          evt_ioc_o <= ioc_q;
          st_q <= X_IDLE;
        end
        default: st_q <= X_IDLE;
      endcase
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
