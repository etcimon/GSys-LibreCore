// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI transfer executor leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Increments bufptr_q directly (0-FO4 buf_addr_o), precomputes len_m1_q at
// capture, tracks sent_zero_q (0-FO4 SOP), and isolates 4 always_ff domains
// (H-PT1 / A134).

module g6lc_xhci_xfer (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         test_en_i,

    input  logic         trb_valid_i,
    input  logic [127:0] trb_data_i,
    output logic         trb_advance_o,

    output logic [7:0]   stream_data_o,
    output logic         stream_valid_o,
    output logic         stream_sop_o,
    output logic         stream_eop_o,
    input  logic         stream_ready_i,

    output logic [63:0]  buf_addr_o,
    output logic         buf_req_o,
    input  logic [7:0]   buf_data_i,
    input  logic         buf_valid_i,

    output logic         xfer_done_o,
    output logic         evt_ioc_o,
    output logic         busy_o
);

  typedef enum logic [2:0] {X_IDLE, X_HDR, X_FETCH, X_STREAM, X_DONE} xst_e;
  xst_e        st_q;
  logic [63:0] bufptr_q;
  logic [23:0] len_m1_q;
  logic        ioc_q;
  logic [23:0] sent_q;
  logic        sent_zero_q;

  assign trb_advance_o = (st_q == X_IDLE) && trb_valid_i;
  assign busy_o        = (st_q != X_IDLE);
  assign buf_addr_o    = bufptr_q;
  assign buf_req_o     = (st_q == X_FETCH);

  wire ev_cap    = (st_q == X_IDLE)   && trb_valid_i;
  wire ev_fetch  = (st_q == X_FETCH)  && buf_valid_i;
  wire ev_stream = (st_q == X_STREAM) && stream_ready_i;
  wire ev_done   = (st_q == X_DONE);
  wire at_last   = (sent_q == len_m1_q);

  // Domain 1: FSM state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      st_q <= X_IDLE;
    end else begin
      unique case (st_q)
        X_IDLE:   if (trb_valid_i)    st_q <= X_FETCH;
        X_FETCH:  if (buf_valid_i)    st_q <= X_STREAM;
        X_STREAM: if (stream_ready_i) st_q <= at_last ? X_DONE : X_FETCH;
        X_DONE:   st_q <= X_IDLE;
        default:  st_q <= X_IDLE;
      endcase
    end
  end

  // Domain 2: Write-once TRB metadata
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_meta
    if (!rst_ni) begin
      len_m1_q <= 24'd0;
      ioc_q    <= 1'b0;
    end else if (ev_cap) begin
      len_m1_q <= {8'd0, trb_data_i[87:72]} - 24'd1;
      ioc_q    <= trb_data_i[101];
    end
  end

  // Domain 3: Buffer pointer & byte counter
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptr
    if (!rst_ni) begin
      bufptr_q    <= 64'd0;
      sent_q      <= 24'd0;
      sent_zero_q <= 1'b1;
    end else if (ev_cap) begin
      bufptr_q    <= trb_data_i[63:0];
      sent_q      <= 24'd0;
      sent_zero_q <= 1'b1;
    end else if (ev_stream && !at_last) begin
      bufptr_q    <= bufptr_q + 64'd1;
      sent_q      <= sent_q + 24'd1;
      sent_zero_q <= 1'b0;
    end
  end

  // Domain 4: Stream & completion outputs
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_out
    if (!rst_ni) begin
      stream_data_o  <= 8'd0;
      stream_valid_o <= 1'b0;
      stream_sop_o   <= 1'b0;
      stream_eop_o   <= 1'b0;
      xfer_done_o    <= 1'b0;
      evt_ioc_o      <= 1'b0;
    end else begin
      stream_sop_o <= ev_fetch && sent_zero_q;
      stream_eop_o <= ev_fetch && at_last;
      xfer_done_o  <= ev_done;
      if (ev_done) evt_ioc_o <= ioc_q;
      if (ev_cap || ev_stream) begin
        stream_valid_o <= 1'b0;
      end else if (ev_fetch) begin
        stream_data_o  <= buf_data_i;
        stream_valid_o <= 1'b1;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
