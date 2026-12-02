// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Clock-crossing bridge for network DMA cache-invalidation requests.
//
// The network DMA engine lives in the SoC/fabric clock domain, while the
// hart cache-invalidation consumer lives in the core clock domain.  The
// client protocol is single-outstanding: the source asserts valid until
// ready, then waits for done.  This bridge captures one aligned line address,
// transfers it with a toggle handshake, presents it to the destination
// valid/ready consumer, and returns completion after destination acceptance.
// For the LibreCore WT invalidation input, acceptance is the point at which
// the invalidation request is applied to the cache pipeline.

module g6lc_net_inval_cdc (
  input  logic        src_clk_i,
  input  logic        src_rst_ni,
  input  logic        src_valid_i,
  input  logic [63:0] src_addr_i,
  output logic        src_ready_o,
  output logic        src_done_o,

  input  logic        dst_clk_i,
  input  logic        dst_rst_ni,
  output logic        dst_valid_o,
  output logic [63:0] dst_addr_o,
  input  logic        dst_ready_i
);

  logic        src_busy_q;
  logic [63:0] src_addr_q;
  logic        src_req_tog_q;
  logic        src_ack_meta_q, src_ack_sync_q, src_ack_prev_q;

  logic        dst_busy_q;
  logic [63:0] dst_addr_q;
  logic        dst_ack_tog_q;
  logic        dst_req_meta_q, dst_req_sync_q, dst_req_prev_q;

  wire src_accept = src_valid_i && src_ready_o;
  wire src_ack_edge = src_ack_sync_q ^ src_ack_prev_q;
  wire dst_req_edge = dst_req_sync_q ^ dst_req_prev_q;
  wire dst_accept = dst_valid_o && dst_ready_i;

  assign src_ready_o = !src_busy_q;
  assign src_done_o  = src_ack_edge;
  assign dst_valid_o = dst_busy_q;
  assign dst_addr_o  = dst_addr_q;

  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      src_busy_q    <= 1'b0;
      src_addr_q    <= '0;
      src_req_tog_q <= 1'b0;
    end else begin
      if (src_accept) begin
        src_busy_q    <= 1'b1;
        src_addr_q    <= src_addr_i;
        src_req_tog_q <= ~src_req_tog_q;
      end else if (src_ack_edge) begin
        src_busy_q <= 1'b0;
      end
    end
  end

  // Completion toggle synchronizer, destination -> source.
  always_ff @(posedge src_clk_i or negedge src_rst_ni) begin
    if (!src_rst_ni) begin
      src_ack_meta_q <= 1'b0;
      src_ack_sync_q <= 1'b0;
      src_ack_prev_q <= 1'b0;
    end else begin
      src_ack_meta_q <= dst_ack_tog_q;
      src_ack_sync_q <= src_ack_meta_q;
      src_ack_prev_q <= src_ack_sync_q;
    end
  end

  // Request toggle synchronizer, source -> destination.  The address bus is
  // not synchronized bit-by-bit because it is captured before the request
  // toggle and held stable until the acknowledgement returns.
  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      dst_req_meta_q <= 1'b0;
      dst_req_sync_q <= 1'b0;
      dst_req_prev_q <= 1'b0;
    end else begin
      dst_req_meta_q <= src_req_tog_q;
      dst_req_sync_q <= dst_req_meta_q;
      dst_req_prev_q <= dst_req_sync_q;
    end
  end

  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      dst_busy_q    <= 1'b0;
      dst_addr_q    <= '0;
      dst_ack_tog_q <= 1'b0;
    end else begin
      if (dst_req_edge && !dst_busy_q) begin
        dst_busy_q <= 1'b1;
        dst_addr_q <= src_addr_q;
      end else if (dst_accept) begin
        dst_busy_q    <= 1'b0;
        dst_ack_tog_q <= ~dst_ack_tog_q;
      end
    end
  end

endmodule
