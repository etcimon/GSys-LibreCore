// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Reference serial medium for the 16-bit PMA seam. PMA units cross into the
// serial-bit clock domain, serialize bit zero first, deserialize contiguously,
// and cross back into the PMA clock domain. The source and sink rates must be
// exactly one 16-bit unit per sixteen bit clocks; small elastic FIFOs absorb
// only gray-pointer synchronization phase. This is a logical ordering/CDC
// reference model, not a high-speed analog SerDes/CDR model.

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
  integer      align_count;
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

  // Wait for a small elastic backlog, then consume continuously. The exact
  // 16:1 integer-rate medium then has no throughput bubbles; the backlog only
  // absorbs pointer-synchronization phase.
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

  // Start the receive unit boundary five bit periods after the first accepted
  // serialized unit. This intentionally misaligns the parallel-unit boundary
  // so downstream 64B/66B block lock must perform real bit-slip alignment.
  always_ff @(posedge bit_clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      align_count <= -1;
    end else begin
      if (align_count < 0 && ser_valid && ser_ready) align_count <= 0;
      else if (align_count >= 0 && align_count < 6) align_count <= align_count + 1;
    end
  end
  assign rx_align = (align_count == 5);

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
  assign rx_valid_o = rx_consume_enable && rx_unit_valid;
  assign rx_data_o = rx_unit_data;

  assign tx_fifo_overrun_o = tx_valid_i && !tx_fifo_ready;
  assign rx_fifo_overrun_o = deser_unit_valid && !rx_fifo_ready;

endmodule
