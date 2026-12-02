// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Dedicated network single-beat DMA seam to AXI4 master adapter.
//
// Unlike the time-shared Storamic adapter, this block owns its crossbar slave
// port exclusively. Consecutive reads are pipelined through a small address
// FIFO and issued as fixed-ID INCR transactions. Contiguous queued reads are
// coalesced into bursts of up to four beats after a short accumulation window;
// non-contiguous or tail requests still issue as smaller bursts. AXI returns
// same-ID read data in order, so no response tags are required. Writes remain
// serialized through AW/W/B and the device-write cache-invalidation sideband. A write is
// accepted only after all previously accepted reads have returned, and no read
// is accepted while a write is active; this preserves the stronger ordering
// contract of the original serialized network DMA path without sacrificing read
// throughput within a read run.
//
// Timing impact: the address FIFO pointers and outstanding counters are small
// registered state. AXI request generation is one pipeline stage removed from
// the network queue engines and does not extend the existing MMIO or fabric
// valid/ready combinational cones.

module g6lc_net_dma_axi #(
  parameter integer IdWidth = 4,
  parameter logic [IdWidth-1:0] DmaId = '0,
  parameter bit InvalEn = 1'b0,
  parameter integer ReadDepth = 8,
  parameter integer BurstBeats = 4,
  parameter integer BurstWait = 3,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic
) (
  input  logic clk_i,
  input  logic rst_ni,
  output logic inflight_o,

  input  logic        dma_req_i,
  output logic        dma_gnt_o,
  input  logic        dma_we_i,
  input  logic [63:0] dma_addr_i,
  input  logic [63:0] dma_wdata_i,
  input  logic [7:0]  dma_be_i,
  output logic        dma_rvalid_o,
  output logic [63:0] dma_rdata_o,
  output logic        dma_err_o,

  output axi_req_t  mst_req_o,
  input  axi_resp_t mst_resp_i,

  output logic        inval_valid_o,
  output logic [63:0] inval_addr_o,
  input  logic        inval_ready_i,
  input  logic        inval_done_i
);

  localparam integer PtrW = (ReadDepth > 1) ? $clog2(ReadDepth) : 1;
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);
  localparam logic [PtrW+1:0] ReadDepthTotal = (PtrW+2)'(ReadDepth);
  localparam logic [3:0] BurstBeatsCount = 4'(BurstBeats);
  localparam logic [1:0] BurstWaitCount = 2'(BurstWait);

  typedef enum logic [2:0] {WIdle, WAddr, WWait, WInv, WInvWait, WDone} wphase_t;

  wphase_t wphase_q;
  logic aw_done_q, w_done_q;
  logic [63:0] waddr_q, wdata_q;
  logic [7:0] wbe_q;
  logic werr_q;

  logic [63:0] rd_addr_q [ReadDepth];
  logic rd_contig_q [ReadDepth];
  logic [63:0] rd_last_addr_q;
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic [PtrW:0] rd_out_q;
  logic [PtrW+1:0] rd_total;
  logic [1:0] issue_delay_q;
  logic [3:0] burst_len;
  logic [3:0] contiguous_len;
  logic [9:0] boundary_len;
  logic issue_window_done;
  logic [63:0] rd_head0;
  logic rd_contig1, rd_contig2, rd_contig3;

  logic write_active, read_full, write_fire, read_fire;
  logic ar_hs, r_hs;

  assign write_active = wphase_q != WIdle;
  assign rd_total = {1'b0, rd_count_q} + {1'b0, rd_out_q};
  assign read_full = rd_total >= ReadDepthTotal;

  // Reads may enter whenever the write side is idle and the request FIFO has
  // space. Writes are a read/write ordering barrier: they wait for all queued
  // and issued reads to drain before acceptance.
  assign dma_gnt_o = dma_we_i ?
                     (!write_active && (rd_count_q == 0) && (rd_out_q == 0)) :
                     (!write_active && !read_full);
  assign write_fire = dma_req_i && dma_gnt_o && dma_we_i;
  assign read_fire = dma_req_i && dma_gnt_o && !dma_we_i;

  assign ar_hs = mst_req_o.ar_valid && mst_resp_i.ar_ready;
  assign r_hs = mst_resp_i.r_valid;

  function automatic logic [PtrW-1:0] ptr_next(input logic [PtrW-1:0] ptr);
    if (ptr == PtrW'(ReadDepth-1)) return '0;
    return ptr + 1'b1;
  endfunction

  function automatic logic [PtrW-1:0] ptr_add(input logic [PtrW-1:0] ptr,
                                              input integer inc);
    logic [PtrW-1:0] result;
    begin
      result = ptr;
      for (int i = 0; i < BurstBeats; i++) begin
        if (i < inc) result = ptr_next(result);
      end
      return result;
    end
  endfunction

  assign rd_head0 = rd_addr_q[rd_rptr_q];
  assign rd_contig1 = rd_contig_q[ptr_add(rd_rptr_q, 1)];
  assign rd_contig2 = rd_contig_q[ptr_add(rd_rptr_q, 2)];
  assign rd_contig3 = rd_contig_q[ptr_add(rd_rptr_q, 3)];

  // Count the contiguous run at the head of the request FIFO. Contiguity is
  // registered once when each request enters, so the issue path only combines
  // a few FIFO bits rather than a chain of 64-bit address comparators. A request run
  // may never cross the AXI 4 KiB boundary; because requests are aligned
  // eight-byte beats, the beat index within the page gives that cap directly.
  always_comb begin
    contiguous_len = 4'd1;
    if ((BurstBeats >= 2) && (rd_count_q >= 2) &&
        rd_contig1) contiguous_len = 4'd2;
    if ((BurstBeats >= 3) && (rd_count_q >= 3) && (contiguous_len == 4'd2) &&
        (rd_contig1 && rd_contig2)) contiguous_len = 4'd3;
    if ((BurstBeats >= 4) && (rd_count_q >= 4) && (contiguous_len == 4'd3) &&
        (rd_contig1 && rd_contig2 && rd_contig3)) contiguous_len = 4'd4;
    if (contiguous_len > BurstBeatsCount) contiguous_len = BurstBeatsCount;

    boundary_len = 10'd512 - {1'b0, rd_head0[11:3]};
    burst_len = contiguous_len;
    if ({22'h0, boundary_len} < {28'h0, burst_len}) burst_len = boundary_len[3:0];
  end

  assign issue_window_done = (rd_count_q >= (PtrW+1)'(BurstBeats)) ||
                             (issue_delay_q >= BurstWaitCount);

  always_comb begin
    mst_req_o = '0;

    mst_req_o.ar.id = DmaId;
    mst_req_o.ar.addr = rd_addr_q[rd_rptr_q];
    mst_req_o.ar.len = {4'h0, burst_len} - 8'd1;
    mst_req_o.ar.size = 3'd3;
    mst_req_o.ar.burst = 2'b01;
    mst_req_o.ar.cache = 4'b0010;
    mst_req_o.ar_valid = (rd_count_q != 0) && issue_window_done;
    mst_req_o.r_ready = 1'b1;

    mst_req_o.aw.id = DmaId;
    mst_req_o.aw.addr = waddr_q;
    mst_req_o.aw.len = 8'd0;
    mst_req_o.aw.size = 3'd3;
    mst_req_o.aw.burst = 2'b01;
    mst_req_o.aw.cache = 4'b0010;
    mst_req_o.aw_valid = (wphase_q == WAddr) && !aw_done_q;
    mst_req_o.w.data = wdata_q;
    mst_req_o.w.strb = wbe_q;
    mst_req_o.w.last = 1'b1;
    mst_req_o.w_valid = (wphase_q == WAddr) && !w_done_q;
    mst_req_o.b_ready = (wphase_q == WWait);
  end

  assign dma_rvalid_o = r_hs || (wphase_q == WDone);
  assign dma_rdata_o = (wphase_q == WDone) ? 64'h0 : mst_resp_i.r.data;
  assign dma_err_o = (wphase_q == WDone) ? werr_q : mst_resp_i.r.resp[1];
  assign inval_valid_o = InvalEn && (wphase_q == WInv);
  assign inval_addr_o = waddr_q & ~64'h3F;
  assign inflight_o = rst_ni && (write_active || (rd_count_q != 0) || (rd_out_q != 0));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      wphase_q <= WIdle;
      aw_done_q <= 1'b0;
      w_done_q <= 1'b0;
      waddr_q <= '0;
      wdata_q <= '0;
      wbe_q <= '0;
      werr_q <= 1'b0;
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      rd_out_q <= '0;
      issue_delay_q <= '0;
      rd_last_addr_q <= '0;
    end else begin
      if (read_fire) begin
        rd_addr_q[rd_wptr_q] <= dma_addr_i;
        rd_contig_q[rd_wptr_q] <= (rd_count_q != 0) &&
                                  (dma_addr_i == (rd_last_addr_q + 64'd8));
        rd_last_addr_q <= dma_addr_i;
        rd_wptr_q <= ptr_next(rd_wptr_q);
      end
      if (ar_hs) rd_rptr_q <= ptr_add(rd_rptr_q, integer'(burst_len));
      rd_count_q <= rd_count_q + (read_fire ? (PtrW+1)'(1) : '0) -
                    (ar_hs ? (PtrW+1)'(burst_len) : '0);
      rd_out_q <= rd_out_q +
                  (ar_hs ? (PtrW+1)'(burst_len) : '0) -
                  (r_hs ? (PtrW+1)'(1) : '0);
      if (ar_hs || (rd_count_q == 0)) issue_delay_q <= '0;
      else if (issue_delay_q < BurstWaitCount) issue_delay_q <= issue_delay_q + 1'b1;

      unique case (wphase_q)
        WIdle: begin
          aw_done_q <= 1'b0;
          w_done_q <= 1'b0;
          if (write_fire) begin
            waddr_q <= dma_addr_i;
            wdata_q <= dma_wdata_i;
            wbe_q <= dma_be_i;
            werr_q <= 1'b0;
            wphase_q <= WAddr;
          end
        end
        WAddr: begin
          if (mst_req_o.aw_valid && mst_resp_i.aw_ready) aw_done_q <= 1'b1;
          if (mst_req_o.w_valid && mst_resp_i.w_ready) w_done_q <= 1'b1;
          if ((aw_done_q || mst_resp_i.aw_ready) && (w_done_q || mst_resp_i.w_ready))
            wphase_q <= WWait;
        end
        WWait: begin
          if (mst_resp_i.b_valid) begin
            werr_q <= mst_resp_i.b.resp[1];
            wphase_q <= InvalEn ? WInv : WDone;
          end
        end
        WInv: begin
          if (inval_ready_i) wphase_q <= inval_done_i ? WDone : WInvWait;
        end
        WInvWait: begin
          if (inval_done_i) wphase_q <= WDone;
        end
        WDone: wphase_q <= WIdle;
        default: wphase_q <= WIdle;
      endcase
    end
  end

endmodule
