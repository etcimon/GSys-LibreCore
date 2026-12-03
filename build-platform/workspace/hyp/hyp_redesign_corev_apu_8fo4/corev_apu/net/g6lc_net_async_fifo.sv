// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// First-party gray-pointer asynchronous FIFO used by network PHY adapters.
// Depth is 2**LogDepth. The write and read sides have independent clocks and
// asynchronous-active-low resets. Data is written only in the source domain;
// the destination reads locations whose write pointer has already crossed
// through the two-stage gray-pointer synchronizer. This is the correctness
// model for small CDC fifo arrays; deep production packet buffers replace the
// behavioral array with a timing-qualified SRAM/Flop macro implementation.

module g6lc_net_async_fifo #(
  parameter integer Width = 8,
  parameter integer LogDepth = 4,
  parameter integer SyncStages = 2
) (
  input  logic             src_clk_i,
  input  logic             src_rst_ni,
  input  logic [Width-1:0] src_data_i,
  input  logic             src_valid_i,
  output logic             src_ready_o,

  input  logic             dst_clk_i,
  input  logic             dst_rst_ni,
  output logic [Width-1:0] dst_data_o,
  output logic             dst_valid_o,
  input  logic             dst_ready_i,
  output logic [LogDepth:0] dst_level_o,
  output logic [LogDepth:0] src_level_o
);

  localparam integer Depth = 1 << LogDepth;

  logic [LogDepth:0] wbin_q, wgray_q;
  logic [LogDepth:0] rbin_q, rgray_q;
  logic [LogDepth:0] rgray_sync_q [0:SyncStages-1];
  logic [LogDepth:0] wgray_sync_q [0:SyncStages-1];

  function automatic logic [LogDepth:0] bin2gray(input logic [LogDepth:0] value);
    return (value >> 1) ^ value;
  endfunction

  function automatic logic [LogDepth:0] gray2bin(input logic [LogDepth:0] value);
    logic [LogDepth:0] result;
    begin
      result[LogDepth] = value[LogDepth];
      for (int i = LogDepth-1; i >= 0; i--) begin
        result[i] = result[i+1] ^ value[i];
      end
      return result;
    end
  endfunction

  wire src_fire = src_valid_i && src_ready_o;
  wire dst_fire = dst_valid_o && dst_ready_i;
  wire [LogDepth:0] rbin_in_src = gray2bin(rgray_sync_q[SyncStages-1]);
  wire [LogDepth:0] wbin_in_dst = gray2bin(wgray_sync_q[SyncStages-1]);
  wire [LogDepth:0] src_level = wbin_q - rbin_in_src;

  assign src_ready_o = (src_level != (LogDepth+1)'(Depth));
  assign dst_valid_o = (dst_level_o != '0);
  assign dst_level_o = wbin_in_dst - rbin_q;
  assign src_level_o = src_level;
  g6lc_net_async_fifo_mem #(
    .Width(Width), .LogDepth(LogDepth)
  ) i_mem (
    .clk_i(src_clk_i), .we_i(src_fire),
    .waddr_i(wbin_q[LogDepth-1:0]), .wdata_i(src_data_i),
    .raddr_i(rbin_q[LogDepth-1:0]), .rdata_o(dst_data_o)
  );

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      wbin_q  <= '0;
      wgray_q <= '0;
    end else if (src_fire) begin
      wbin_q  <= wbin_q + {{LogDepth{1'b0}}, 1'b1};
      wgray_q <= bin2gray(wbin_q + {{LogDepth{1'b0}}, 1'b1});
    end
  end

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      for (int i = 0; i < SyncStages; i++) rgray_sync_q[i] <= '0;
    end else begin
      rgray_sync_q[0] <= rgray_q;
      for (int i = 1; i < SyncStages; i++) rgray_sync_q[i] <= rgray_sync_q[i-1];
    end
  end

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      rbin_q  <= '0;
      rgray_q <= '0;
    end else if (dst_fire) begin
      rbin_q  <= rbin_q + {{LogDepth{1'b0}}, 1'b1};
      rgray_q <= bin2gray(rbin_q + {{LogDepth{1'b0}}, 1'b1});
    end
  end

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      for (int i = 0; i < SyncStages; i++) wgray_sync_q[i] <= '0;
    end else begin
      wgray_sync_q[0] <= wgray_q;
      for (int i = 1; i < SyncStages; i++) wgray_sync_q[i] <= wgray_sync_q[i-1];
    end
  end

endmodule
