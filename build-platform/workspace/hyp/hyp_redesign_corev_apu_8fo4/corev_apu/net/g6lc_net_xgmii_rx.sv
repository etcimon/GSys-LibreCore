// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Lane-aware XGMII receive adapter for the first-party wide wire stream.
// START is accepted in lane 0 or lane 4 of the 64-bit two-column XGMII
// representation, converted back to the first preamble octet, and TERMINATE
// becomes end-of-frame. The lane-sequential wire byte stream is realigned into
// per-frame 64-bit beats before crossing into the system clock domain. A full
// assembled beat is withheld until either another data octet proves that it is
// not final or TERMINATE marks it as the final beat. A shallow xgmii-clock
// beat ring absorbs the transient two-beat alignment case at a frame boundary;
// XGMII has no receive backpressure, so persistent downstream overflow remains
// sticky protocol-visible loss.

module g6lc_net_xgmii_rx #(
  parameter integer LogDepth = 7
) (
  input  logic        xgmii_clk_i,
  input  logic        xgmii_rst_ni,
  input  logic [63:0] xgmii_rxd_i,
  input  logic [7:0]  xgmii_rxc_i,

  input  logic        sys_clk_i,
  input  logic        sys_rst_ni,
  output logic        m_valid_o,
  input  logic        m_ready_i,
  output logic [63:0] m_data_o,
  output logic [3:0]  m_len_o,
  output logic        m_sof_o,
  output logic        m_eof_o,
  output logic        overflow_o,
  output logic        protocol_error_o,
  output logic [LogDepth:0] level_o
);

  localparam logic [7:0] XGMII_IDLE  = 8'h07;
  localparam logic [7:0] XGMII_START = 8'hfb;
  localparam logic [7:0] XGMII_TERM  = 8'hfd;
  localparam logic [7:0] XGMII_ERROR = 8'hfe;

  localparam integer RingLogDepth = 4;
  localparam integer RingDepth = 1 << RingLogDepth;

  logic [69:0] ring_mem [0:RingDepth-1];
  logic [RingLogDepth-1:0] ring_wptr_q, ring_rptr_q;
  logic [RingLogDepth:0] ring_count_q;

  logic [69:0] fifo_src_data;
  logic fifo_src_valid, fifo_src_ready;
  logic [69:0] fifo_dst_data;

  assign fifo_src_valid = (ring_count_q != '0);
  assign fifo_src_data = ring_mem[ring_rptr_q];
  wire ring_pop = fifo_src_valid && fifo_src_ready;

  g6lc_net_async_fifo #(
    .Width(70), .LogDepth(LogDepth), .SyncStages(2)
  ) i_fifo (
    .src_clk_i(xgmii_clk_i), .src_rst_ni(xgmii_rst_ni),
    .src_data_i(fifo_src_data), .src_valid_i(fifo_src_valid), .src_ready_o(fifo_src_ready),
    .dst_clk_i(sys_clk_i), .dst_rst_ni(sys_rst_ni),
    .dst_data_o(fifo_dst_data), .dst_valid_o(m_valid_o),
    .dst_ready_i(m_ready_i), .dst_level_o(level_o), .src_level_o()
  );

  assign m_data_o = fifo_dst_data[63:0];
  assign m_len_o  = fifo_dst_data[67:64];
  assign m_sof_o  = fifo_dst_data[68];
  assign m_eof_o  = fifo_dst_data[69];

  task automatic append_frame_byte(
    input  logic [7:0]  bytev,
    inout  logic [63:0] asm_data,
    inout  logic [3:0]  asm_count,
    inout  logic        asm_sof,
    inout  logic [1:0]  prod_count,
    inout  logic [69:0] prod0,
    inout  logic [69:0] prod1
  );
    begin
      if (asm_count == 4'd8) begin
        if (prod_count == 2'd0) prod0 = {1'b0, asm_sof, 4'd8, asm_data};
        else                    prod1 = {1'b0, asm_sof, 4'd8, asm_data};
        prod_count = prod_count + 2'd1;
        asm_count = 4'd0;
        asm_sof = 1'b0;
        asm_data = 64'h0;
      end
      asm_data[asm_count*8 +: 8] = bytev;
      asm_count = asm_count + 4'd1;
    end
  endtask

  task automatic flush_frame_eof(
    inout  logic [63:0] asm_data,
    inout  logic [3:0]  asm_count,
    inout  logic        asm_sof,
    inout  logic [1:0]  prod_count,
    inout  logic [69:0] prod0,
    inout  logic [69:0] prod1
  );
    begin
      if (asm_count != 4'd0) begin
        if (prod_count == 2'd0) prod0 = {1'b1, asm_sof, asm_count, asm_data};
        else                    prod1 = {1'b1, asm_sof, asm_count, asm_data};
        prod_count = prod_count + 2'd1;
      end
      asm_count = 4'd0;
      asm_sof = 1'b0;
      asm_data = 64'h0;
    end
  endtask

  logic in_frame_q;
  logic [63:0] asm_data_q;
  logic [3:0] asm_count_q;
  logic asm_sof_q;
  logic overflow_q, protocol_error_q;

  logic in_frame_v;
  logic [63:0] asm_data_v;
  logic [3:0] asm_count_v;
  logic asm_sof_v;
  logic [1:0] prod_count_v;
  logic [69:0] prod0_v, prod1_v;
  logic proto_set_v;

  always_comb begin
    in_frame_v = in_frame_q;
    asm_data_v = asm_data_q;
    asm_count_v = asm_count_q;
    asm_sof_v = asm_sof_q;
    prod_count_v = 2'd0;
    prod0_v = '0;
    prod1_v = '0;
    proto_set_v = 1'b0;

    for (int lane = 0; lane < 8; lane++) begin
      logic [7:0] bytev;
      bytev = xgmii_rxd_i[lane*8 +: 8];
      if (xgmii_rxc_i[lane]) begin
        if (bytev == XGMII_START) begin
          if (lane != 0 && lane != 4) proto_set_v = 1'b1;
          if (in_frame_v) begin
            proto_set_v = 1'b1;
          end else begin
            in_frame_v = 1'b1;
            asm_data_v = 64'h0;
            asm_count_v = 4'd0;
            asm_sof_v = 1'b1;
            append_frame_byte(8'h55, asm_data_v, asm_count_v, asm_sof_v,
                              prod_count_v, prod0_v, prod1_v);
          end
        end else if (bytev == XGMII_TERM) begin
          if (!in_frame_v) begin
            proto_set_v = 1'b1;
          end else begin
            flush_frame_eof(asm_data_v, asm_count_v, asm_sof_v,
                            prod_count_v, prod0_v, prod1_v);
            in_frame_v = 1'b0;
          end
        end else if (bytev == XGMII_ERROR) begin
          if (!in_frame_v) begin
            proto_set_v = 1'b1;
          end else begin
            append_frame_byte(8'h00, asm_data_v, asm_count_v, asm_sof_v,
                              prod_count_v, prod0_v, prod1_v);
            proto_set_v = 1'b1;
          end
        end else if (bytev == XGMII_IDLE) begin
          if (in_frame_v) proto_set_v = 1'b1;
        end else begin
          if (in_frame_v) begin
            append_frame_byte(8'h00, asm_data_v, asm_count_v, asm_sof_v,
                              prod_count_v, prod0_v, prod1_v);
          end
          proto_set_v = 1'b1;
        end
      end else begin
        if (!in_frame_v) begin
          proto_set_v = 1'b1;
        end else begin
          append_frame_byte(bytev, asm_data_v, asm_count_v, asm_sof_v,
                            prod_count_v, prod0_v, prod1_v);
        end
      end
    end
  end

  logic [RingLogDepth:0] ring_space_v;
  logic [1:0] ring_write_count_v;
  logic overflow_set_v;

  always_comb begin
    ring_space_v = (RingLogDepth+1)'(RingDepth) - ring_count_q + {{RingLogDepth{1'b0}}, ring_pop};
    if (ring_space_v == '0) begin
      ring_write_count_v = 2'd0;
    end else if (ring_space_v == {{RingLogDepth{1'b0}}, 1'b1}) begin
      ring_write_count_v = (prod_count_v == 2'd0) ? 2'd0 : 2'd1;
    end else begin
      ring_write_count_v = prod_count_v;
    end
    overflow_set_v = (32'(prod_count_v) > 32'(ring_space_v));
  end

  assign overflow_o = overflow_q;
  assign protocol_error_o = protocol_error_q;

  function automatic logic [RingLogDepth-1:0] ring_ptr_add(input logic [RingLogDepth-1:0] ptr, input integer value);
    return ptr + RingLogDepth'(value);
  endfunction

  always_ff @(posedge xgmii_clk_i or negedge xgmii_rst_ni) begin
    if (!xgmii_rst_ni) begin
      ring_wptr_q <= '0;
      ring_rptr_q <= '0;
      ring_count_q <= '0;
      in_frame_q <= 1'b0;
      asm_data_q <= '0;
      asm_count_q <= '0;
      asm_sof_q <= 1'b0;
      overflow_q <= 1'b0;
      protocol_error_q <= 1'b0;
    end else begin
      for (int wi = 0; wi < 2; wi++) begin
        if (wi < ring_write_count_v) begin
          ring_mem[ring_ptr_add(ring_wptr_q, wi)] <= (wi == 0) ? prod0_v : prod1_v;
        end
      end
      ring_wptr_q <= ring_ptr_add(ring_wptr_q, integer'(ring_write_count_v));
      if (ring_pop) ring_rptr_q <= ring_ptr_add(ring_rptr_q, 1);
      ring_count_q <= ring_count_q + (RingLogDepth+1)'(ring_write_count_v) - {{RingLogDepth{1'b0}}, ring_pop};

      in_frame_q <= in_frame_v;
      asm_data_q <= asm_data_v;
      asm_count_q <= asm_count_v;
      asm_sof_q <= asm_sof_v;
      if (overflow_set_v) overflow_q <= 1'b1;
      if (proto_set_v) protocol_error_q <= 1'b1;
    end
  end

endmodule
