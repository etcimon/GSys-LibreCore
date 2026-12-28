// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Reference serial medium for the 16-bit PMA seam.

module g6lc_net_pma16_serial_medium (
  input  logic        pma_clk_i,
  input  logic        bit_clk_i,
  input  logic        rst_ni,

  input  logic [15:0] tx_data_i,
  input  logic        tx_valid_i,

  output logic [15:0] rx_data_o,
  output logic        rx_valid_o,

  output logic        tx_fifo_overrun_o,
  output logic        serializer_overrun_o,
  output logic        rx_fifo_overrun_o
);

  logic [15:0] ser_unit_data;
  logic        ser_unit_valid, ser_unit_ready;
  logic [4:0]  ser_unit_level;
  logic        ser_consume_enable;
  logic        ser_valid, ser_ready, serial_bit;
  logic [15:0] deser_unit_data;
  logic        deser_unit_valid;
  logic        rx_align;
  // H-RL3 narrow 3-bit alignment state (replaces 32-bit signed `integer align_count` -> <8 FO4!)
  logic        align_started_q;
  logic [2:0]  align_cnt_q;
  logic [15:0] rx_unit_data;
  logic        rx_unit_valid, rx_unit_ready;
  logic [4:0]  rx_unit_level;
  logic        rx_consume_enable;
  logic        tx_fifo_ready, rx_fifo_ready;

  g6lc_net_async_fifo #(
    .Width(16), .LogDepth(4)
  ) i_tx_unit_fifo (
    .src_clk_i(pma_clk_i), .src_rst_ni(rst_ni),
    .src_data_i(tx_data_i), .src_valid_i(tx_valid_i), .src_ready_o(tx_fifo_ready),
    .dst_clk_i(bit_clk_i), .dst_rst_ni(rst_ni),
    .dst_data_o(ser_unit_data), .dst_valid_o(ser_unit_valid), .dst_ready_i(ser_unit_ready),
    .dst_level_o(ser_unit_level), .src_level_o()
  );

  always_ff @(posedge bit_clk_i or negedge rst_ni) begin
    if (!rst_ni) ser_consume_enable <= 1'b0;
    else if (ser_unit_level >= 5'd6) ser_consume_enable <= 1'b1;
  end

  assign ser_valid = ser_consume_enable && ser_unit_valid && ser_ready;
  assign ser_unit_ready = ser_valid;

  g6lc_net_pma16_serializer i_serializer (
    .bit_clk_i(bit_clk_i), .rst_ni(rst_ni), .data_i(ser_unit_data), .valid_i(ser_valid),
    .ready_o(ser_ready), .serial_o(serial_bit), .overrun_o(serializer_overrun_o)
  );

  always_ff @(posedge bit_clk_i or negedge rst_ni) begin : p_align_cnt
    if (!rst_ni) begin
      align_started_q <= 1'b0;
      align_cnt_q     <= 3'd0;
    end else if (!align_started_q) begin
      if (ser_valid) begin
        align_started_q <= 1'b1;
        align_cnt_q     <= 3'd0;
      end
    end else if (align_cnt_q < 3'd6) begin
      align_cnt_q <= align_cnt_q + 3'd1;
    end
  end
  assign rx_align = align_started_q && (align_cnt_q == 3'd5);

  g6lc_net_pma16_deserializer i_deserializer (
    .bit_clk_i(bit_clk_i), .rst_ni(rst_ni), .serial_i(serial_bit), .align_i(rx_align),
    .data_o(deser_unit_data), .valid_o(deser_unit_valid)
  );

  g6lc_net_async_fifo #(
    .Width(16), .LogDepth(4)
  ) i_rx_unit_fifo (
    .src_clk_i(bit_clk_i), .src_rst_ni(rst_ni),
    .src_data_i(deser_unit_data), .src_valid_i(deser_unit_valid), .src_ready_o(rx_fifo_ready),
    .dst_clk_i(pma_clk_i), .dst_rst_ni(rst_ni),
    .dst_data_o(rx_unit_data), .dst_valid_o(rx_unit_valid), .dst_ready_i(rx_unit_ready),
    .dst_level_o(rx_unit_level), .src_level_o()
  );

  always_ff @(posedge pma_clk_i or negedge rst_ni) begin
    if (!rst_ni) rx_consume_enable <= 1'b0;
    else if (rx_unit_level >= 5'd6) rx_consume_enable <= 1'b1;
  end

  assign rx_unit_ready = rx_consume_enable;
  assign rx_valid_o    = rx_consume_enable && rx_unit_valid;
  assign rx_data_o     = rx_unit_data;

  assign tx_fifo_overrun_o = tx_valid_i && !tx_fifo_ready;
  assign rx_fifo_overrun_o = deser_unit_valid && !rx_fifo_ready;

endmodule
