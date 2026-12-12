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
// queued contiguous writes are coalesced into fixed-ID INCR bursts of up to
// four naturally aligned beats. Write bursts are still serialized through
// AW/W/B and the device-write cache-invalidation sideband. Coalescing never
// crosses a 64-byte memory-system line, while the sideband iterates over every
// smaller L1 cache line intersected by the burst. A write is
// accepted only after previously accepted reads have returned, and no read is
// accepted while queued writes or a write burst are active. This preserves the
// read/write ordering contract while allowing write acceptance and response
// completion to pipeline.
//
// Timing impact: the address FIFO pointers and outstanding counters are small
// registered state. AXI request generation is one pipeline stage removed from
// the network queue engines and does not extend the existing MMIO or fabric
// valid/ready combinational cones.

module g6lc_net_dma_axi #(
  parameter integer IdWidth = 4,
  parameter logic [IdWidth-1:0] DmaId = '0,
  parameter bit InvalEn = 1'b0,
  parameter integer InvalLineBytes = 16,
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
  localparam bit ReadDepthPow2 = (ReadDepth > 1) && ((ReadDepth & (ReadDepth - 1)) == 0);
  localparam logic [PtrW:0] ReadDepthCount = (PtrW+1)'(ReadDepth);
  localparam logic [PtrW+1:0] ReadDepthTotal = (PtrW+2)'(ReadDepth);
  localparam logic [3:0] BurstBeatsCount = 4'(BurstBeats);
  localparam logic [1:0] BurstWaitCount = 2'(BurstWait);
  localparam integer InvalLineShift = $clog2(InvalLineBytes);
  localparam logic [5:0] InvalLineMask = (InvalLineBytes >= 64) ? 6'h00 : ~((6'd1 << InvalLineShift) - 6'd1);

  typedef enum logic [2:0] {WIdle, WAddr, WWait, WInv, WInvWait, WDone} wphase_t;

  wphase_t wphase_q;
  // A134 one-hot companion flags for wphase_q and queue occupancy so dma_gnt_o,
  // dma_rdata_o, AXI valids, and inflight_o start directly from 0-FO4 flops.
  logic wphase_idle_q, wphase_addr_q, wphase_wait_q, wphase_inv_q, wphase_done_q;
  logic aw_done_q, w_done_q;
  logic [63:0] waddr_q;
  logic werr_q;

  logic [63:0] wrq_addr_q [ReadDepth];
  logic [63:0] wrq_data_q [ReadDepth];
  logic [7:0] wrq_be_q [ReadDepth];
  logic wrq_contig_q [ReadDepth];
  logic [63:0] wrq_last_next_q;
  logic [PtrW-1:0] wrq_wptr_q, wrq_rptr_q;
  logic [PtrW:0] wrq_count_q;
  logic wrq_empty_q, wrq_full_q, wrq_burst_rdy_q, wr_delay_done_q;
  logic [1:0] wr_issue_delay_q;
  logic [3:0] wburst_len_q, wbeat_idx_q, wrsp_left_q;
  logic [1:0] wburst_m1_q;
  // Write bursts are capped inside a single 64B cache line, so waddr_q[63:6]
  // is invariant across WInv; 6-bit intra-line offsets replace 64-bit add/cmp
  // (ALGORITHMS-EXPERTS Part XII Tree 5).
  logic [5:0] inval_off_q, inval_end_q;
  logic inval_last_q;

  logic [63:0] rd_addr_q [ReadDepth];
  logic rd_contig_q [ReadDepth];
  logic [63:0] rd_last_next_q;
  logic [PtrW-1:0] rd_wptr_q, rd_rptr_q;
  logic [PtrW:0] rd_count_q;
  logic [PtrW:0] rd_out_q;
  // H-RL3: rd_total_q = rd_count_q + rd_out_q cancels ar_hs*burst_len and
  // evolves purely by +read_fire - r_hs; rd_total_empty_q and rd_full_q are
  // A134 companions eliminating the multi-bit add+cmp from dma_gnt_o.
  logic [PtrW+1:0] rd_total_q;
  logic rd_total_empty_q, rd_full_q;
  logic [1:0] issue_delay_q;
  logic [3:0] burst_len;
  logic [3:0] contiguous_len;
  logic [9:0] boundary_len;
  logic issue_window_done;
  logic [63:0] rd_head0;
  logic rd_contig1, rd_contig2, rd_contig3;

  logic [3:0] wburst_len;
  logic [3:0] wcontiguous_len;
  logic [3:0] wline_len;
  logic [9:0] wboundary_len;
  logic write_window_done;
  logic [63:0] wrq_head0;
  logic wrq_contig1, wrq_contig2, wrq_contig3;

  logic write_active, write_busy, read_full, write_full, write_fire, read_fire;
  logic ar_hs, r_hs, aw_hs, w_hs;

  assign write_active = !wphase_idle_q;
  assign write_busy = !wphase_idle_q || !wrq_empty_q;
  assign write_full = wrq_full_q;
  assign read_full = rd_full_q;

  // Reads may enter whenever the write side is idle and the request FIFO has
  // space. Writes are a read/write ordering barrier: they wait for all queued
  // and issued reads to drain before acceptance.
  assign dma_gnt_o = dma_we_i ?
                     (rd_total_empty_q && !wrq_full_q) :
                     (wphase_idle_q && wrq_empty_q && !rd_full_q);
  assign write_fire = dma_req_i && dma_gnt_o && dma_we_i;
  assign read_fire = dma_req_i && dma_gnt_o && !dma_we_i;

  assign ar_hs = mst_req_o.ar_valid && mst_resp_i.ar_ready;
  assign r_hs = mst_resp_i.r_valid;
  assign aw_hs = mst_req_o.aw_valid && mst_resp_i.aw_ready;
  assign w_hs = mst_req_o.w_valid && mst_resp_i.w_ready;

  // Power-of-2 pointer increment folds to wrap-around PtrW-bit +1 (H-RL3).
  wire [PtrW-1:0] rd_wptr_next  = ReadDepthPow2 ? PtrW'(rd_wptr_q + 1'b1)  :
                                  (rd_wptr_q  == PtrW'(ReadDepth-1)) ? '0 : PtrW'(rd_wptr_q  + 1'b1);
  wire [PtrW-1:0] wrq_wptr_next = ReadDepthPow2 ? PtrW'(wrq_wptr_q + 1'b1) :
                                  (wrq_wptr_q == PtrW'(ReadDepth-1)) ? '0 : PtrW'(wrq_wptr_q + 1'b1);
  wire [PtrW-1:0] wrq_rptr_next = ReadDepthPow2 ? PtrW'(wrq_rptr_q + 1'b1) :
                                  (wrq_rptr_q == PtrW'(ReadDepth-1)) ? '0 : PtrW'(wrq_rptr_q + 1'b1);

  // Direct power-of-2 pointer arithmetic removes the serial ptr_add loop (A140).
  assign rd_head0 = rd_addr_q[rd_rptr_q];
  assign rd_contig1 = rd_contig_q[PtrW'(rd_rptr_q + PtrW'(1))];
  assign rd_contig2 = rd_contig_q[PtrW'(rd_rptr_q + PtrW'(2))];
  assign rd_contig3 = rd_contig_q[PtrW'(rd_rptr_q + PtrW'(3))];

  // H-RL3: compute burst_len_m1 in 2-bit space (0..3) directly via ~rd_head0[4:3]
  // — eliminates 10b boundary adder, BurstBeats clamp, and 8b ar.len - 1 subtractor.
  wire rd_ok2 = (BurstBeats >= 2) && (rd_count_q >= (PtrW+1)'(2)) && rd_contig1;
  wire rd_ok3 = (BurstBeats >= 3) && (rd_count_q >= (PtrW+1)'(3)) && rd_ok2 && rd_contig2;
  wire rd_ok4 = (BurstBeats >= 4) && (rd_count_q >= (PtrW+1)'(4)) && rd_ok3 && rd_contig3;
  wire [1:0] rd_contig_m1 = rd_ok4 ? 2'd3 : rd_ok3 ? 2'd2 : rd_ok2 ? 2'd1 : 2'd0;
  wire [1:0] rd_bound_m1  = (&rd_head0[11:5]) ? (~rd_head0[4:3]) : 2'd3;
  wire [1:0] burst_len_m1 = (rd_bound_m1 < rd_contig_m1) ? rd_bound_m1 : rd_contig_m1;
  assign contiguous_len = {2'b00, rd_contig_m1} + 4'd1;
  assign boundary_len   = {8'h0, rd_bound_m1} + 10'd1;
  assign burst_len      = (burst_len_m1 == 2'd3) ? 4'd4 :
                          (burst_len_m1 == 2'd2) ? 4'd3 :
                          (burst_len_m1 == 2'd1) ? 4'd2 : 4'd1;

  assign issue_window_done = (rd_count_q >= (PtrW+1)'(BurstBeats)) ||
                             (issue_delay_q >= BurstWaitCount);

  assign wrq_head0 = wrq_addr_q[wrq_rptr_q];
  assign wrq_contig1 = wrq_contig_q[PtrW'(wrq_rptr_q + PtrW'(1))];
  assign wrq_contig2 = wrq_contig_q[PtrW'(wrq_rptr_q + PtrW'(2))];
  assign wrq_contig3 = wrq_contig_q[PtrW'(wrq_rptr_q + PtrW'(3))];

  // H-RL3: compute wburst_len_m1 directly via 3-bit ~wrq_head0[5:3] (zero adder).
  wire wr_ok2 = (BurstBeats >= 2) && (wrq_count_q >= (PtrW+1)'(2)) && wrq_contig1;
  wire wr_ok3 = (BurstBeats >= 3) && (wrq_count_q >= (PtrW+1)'(3)) && wr_ok2 && wrq_contig2;
  wire wr_ok4 = (BurstBeats >= 4) && (wrq_count_q >= (PtrW+1)'(4)) && wr_ok3 && wrq_contig3;
  wire [1:0] wr_contig_m1  = wr_ok4 ? 2'd3 : wr_ok3 ? 2'd2 : wr_ok2 ? 2'd1 : 2'd0;
  wire [2:0] wr_line_m1    = ~wrq_head0[5:3];
  wire [1:0] wburst_len_m1 = ({1'b0, wr_contig_m1} > wr_line_m1) ? wr_line_m1[1:0] : wr_contig_m1;
  assign wcontiguous_len = {2'b00, wr_contig_m1} + 4'd1;
  assign wline_len       = {1'b0, wr_line_m1} + 4'd1;
  assign wboundary_len   = 10'd0;
  assign wburst_len      = (wburst_len_m1 == 2'd3) ? 4'd4 :
                           (wburst_len_m1 == 2'd2) ? 4'd3 :
                           (wburst_len_m1 == 2'd1) ? 4'd2 : 4'd1;

  assign write_window_done = ((BurstBeats <= 1) ? !wrq_empty_q : wrq_burst_rdy_q) ||
                             ((BurstWait == 0) ? 1'b1 : wr_delay_done_q);

  always_comb begin
    mst_req_o = '0;

    mst_req_o.ar.id = DmaId;
    mst_req_o.ar.addr = rd_addr_q[rd_rptr_q];
    mst_req_o.ar.len = {6'h0, burst_len_m1};
    mst_req_o.ar.size = 3'd3;
    mst_req_o.ar.burst = 2'b01;
    mst_req_o.ar.cache = 4'b0010;
    mst_req_o.ar_valid = (rd_count_q != 0) && issue_window_done;
    mst_req_o.r_ready = 1'b1;

    mst_req_o.aw.id = DmaId;
    mst_req_o.aw.addr = waddr_q;
    mst_req_o.aw.len = {6'h0, wburst_m1_q};
    mst_req_o.aw.size = 3'd3;
    mst_req_o.aw.burst = 2'b01;
    mst_req_o.aw.cache = 4'b0010;
    mst_req_o.aw_valid = wphase_addr_q && !aw_done_q;
    mst_req_o.w.data = wrq_data_q[wrq_rptr_q];
    mst_req_o.w.strb = wrq_be_q[wrq_rptr_q];
    mst_req_o.w.last = (wbeat_idx_q[1:0] == wburst_m1_q);
    mst_req_o.w_valid = wphase_addr_q && !w_done_q;
    mst_req_o.b_ready = wphase_wait_q;
  end

  wire wbeat_last = (wbeat_idx_q[1:0] == wburst_m1_q);

  assign dma_rvalid_o = r_hs || wphase_done_q;
  assign dma_rdata_o = wphase_done_q ? 64'h0 : mst_resp_i.r.data;
  assign dma_err_o = wphase_done_q ? werr_q : mst_resp_i.r.resp[1];
  assign inval_valid_o = InvalEn && wphase_inv_q;
  assign inval_addr_o = {waddr_q[63:6], inval_off_q};
  assign inflight_o = rst_ni && (!wphase_idle_q || !wrq_empty_q || !rd_total_empty_q);

  wire [5:0] wrq_end_byte = wrq_head0[5:0] + {wburst_len[2:0], 3'b000} - 6'd1;
  wire [5:0] inval_start_off = wrq_head0[5:0] & InvalLineMask;
  wire [5:0] inval_end_off   = wrq_end_byte & InvalLineMask;
  wire [5:0] inval_off_next  = inval_off_q + 6'(InvalLineBytes);

  // Split 64-bit contiguous-address checks into 4 parallel 16-bit comparators.
  wire rd_contig_eq = (dma_addr_i[15:0]  == rd_last_next_q[15:0])  &&
                      (dma_addr_i[31:16] == rd_last_next_q[31:16]) &&
                      (dma_addr_i[47:32] == rd_last_next_q[47:32]) &&
                      (dma_addr_i[63:48] == rd_last_next_q[63:48]);
  wire wrq_contig_eq = (dma_addr_i[15:0]  == wrq_last_next_q[15:0])  &&
                       (dma_addr_i[31:16] == wrq_last_next_q[31:16]) &&
                       (dma_addr_i[47:32] == wrq_last_next_q[47:32]) &&
                       (dma_addr_i[63:48] == wrq_last_next_q[63:48]);

  // Separate read-total, read-FIFO, write-FIFO, and write-FSM domains (H-PT1).
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_total
    if (!rst_ni) begin
      rd_total_q <= '0;
      rd_total_empty_q <= 1'b1;
      rd_full_q <= 1'b0;
    end else begin
      unique case ({read_fire, r_hs})
        2'b10: begin
          rd_total_q <= rd_total_q + 1'b1;
          rd_full_q <= (rd_total_q == (ReadDepthTotal - (PtrW+2)'(1)));
          rd_total_empty_q <= 1'b0;
        end
        2'b01: begin
          rd_total_q <= rd_total_q - 1'b1;
          rd_full_q <= 1'b0;
          rd_total_empty_q <= (rd_total_q == (PtrW+2)'(1));
        end
        default: rd_total_q <= rd_total_q;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_fifo
    if (!rst_ni) begin
      rd_wptr_q <= '0;
      rd_rptr_q <= '0;
      rd_count_q <= '0;
      rd_out_q <= '0;
      issue_delay_q <= '0;
      rd_last_next_q <= '0;
    end else begin
      if (read_fire) begin
        rd_addr_q[rd_wptr_q] <= dma_addr_i;
        rd_contig_q[rd_wptr_q] <= (rd_count_q != 0) && rd_contig_eq;
        rd_last_next_q <= dma_addr_i + 64'd8;
        rd_wptr_q <= rd_wptr_next;
      end
      if (ar_hs) rd_rptr_q <= PtrW'(rd_rptr_q + PtrW'(burst_len));
      // H-RL3: +1 - burst_len = -burst_len_m1 and +burst_len - 1 = +burst_len_m1
      // collapse 3-input updates into single 2-input add/sub per case arm.
      unique case ({read_fire, ar_hs})
        2'b10: rd_count_q <= rd_count_q + 1'b1;
        2'b01: rd_count_q <= rd_count_q - (PtrW+1)'(burst_len);
        2'b11: rd_count_q <= rd_count_q - (PtrW+1)'(burst_len_m1);
        default: rd_count_q <= rd_count_q;
      endcase
      unique case ({ar_hs, r_hs})
        2'b10: rd_out_q <= rd_out_q + (PtrW+1)'(burst_len);
        2'b01: rd_out_q <= rd_out_q - 1'b1;
        2'b11: rd_out_q <= rd_out_q + (PtrW+1)'(burst_len_m1);
        default: rd_out_q <= rd_out_q;
      endcase
      if (ar_hs || (rd_count_q == 0)) issue_delay_q <= '0;
      else if (issue_delay_q < BurstWaitCount) issue_delay_q <= issue_delay_q + 1'b1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_fifo
    if (!rst_ni) begin
      wrq_wptr_q <= '0;
      wrq_rptr_q <= '0;
      wrq_count_q <= '0;
      wrq_empty_q <= 1'b1;
      wrq_full_q <= 1'b0;
      wrq_burst_rdy_q <= 1'b0;
      wrq_last_next_q <= '0;
    end else begin
      if (write_fire) begin
        wrq_addr_q[wrq_wptr_q] <= dma_addr_i;
        wrq_data_q[wrq_wptr_q] <= dma_wdata_i;
        wrq_be_q[wrq_wptr_q] <= dma_be_i;
        wrq_contig_q[wrq_wptr_q] <= !wrq_empty_q && wrq_contig_eq;
        wrq_last_next_q <= dma_addr_i + 64'd8;
        wrq_wptr_q <= wrq_wptr_next;
      end
      if (w_hs) wrq_rptr_q <= wrq_rptr_next;
      unique case ({write_fire, w_hs})
        2'b10: begin
          wrq_count_q <= wrq_count_q + 1'b1;
          wrq_full_q <= (wrq_count_q == (ReadDepthCount - (PtrW+1)'(1)));
          wrq_empty_q <= 1'b0;
          wrq_burst_rdy_q <= wrq_burst_rdy_q || (wrq_count_q == (PtrW+1)'(BurstBeats - 1));
        end
        2'b01: begin
          wrq_count_q <= wrq_count_q - 1'b1;
          wrq_full_q <= 1'b0;
          wrq_empty_q <= (wrq_count_q == (PtrW+1)'(1));
          wrq_burst_rdy_q <= wrq_burst_rdy_q && (wrq_count_q != (PtrW+1)'(BurstBeats));
        end
        default: wrq_count_q <= wrq_count_q;
      endcase
    end
  end

  wire wr_start = wphase_idle_q && !wrq_empty_q && write_window_done;
  wire wr_delay_clr = !wphase_idle_q || wrq_empty_q || write_window_done;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_delay
    if (!rst_ni) begin
      wr_issue_delay_q <= '0;
      wr_delay_done_q <= (BurstWait == 0);
    end else if (wr_delay_clr) begin
      wr_issue_delay_q <= '0;
      wr_delay_done_q <= (BurstWait == 0);
    end else if (!wr_delay_done_q) begin
      wr_issue_delay_q <= wr_issue_delay_q + 1'b1;
      wr_delay_done_q <= (wr_issue_delay_q == (BurstWaitCount - 2'd1));
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wburst_meta
    if (!rst_ni) begin
      waddr_q <= '0;
      wburst_len_q <= '0;
      wburst_m1_q <= '0;
      inval_end_q <= '0;
    end else if (wr_start) begin
      waddr_q <= wrq_head0;
      wburst_len_q <= wburst_len;
      wburst_m1_q <= wburst_len_m1;
      inval_end_q <= inval_end_off;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wphase
    if (!rst_ni) begin
      wphase_q <= WIdle;
      wphase_idle_q <= 1'b1;
      wphase_addr_q <= 1'b0;
      wphase_wait_q <= 1'b0;
      wphase_inv_q <= 1'b0;
      wphase_done_q <= 1'b0;
      aw_done_q <= 1'b0;
      w_done_q <= 1'b0;
      werr_q <= 1'b0;
      wbeat_idx_q <= '0;
      wrsp_left_q <= '0;
      inval_off_q <= '0;
      inval_last_q <= 1'b0;
    end else begin
      unique case (wphase_q)
        WIdle: begin
          aw_done_q <= 1'b0;
          w_done_q <= 1'b0;
          wbeat_idx_q <= '0;
          if (wr_start) begin
            inval_off_q <= inval_start_off;
            inval_last_q <= (inval_start_off == inval_end_off);
            werr_q <= 1'b0;
            wphase_q <= WAddr;
            wphase_idle_q <= 1'b0;
            wphase_addr_q <= 1'b1;
          end
        end
        WAddr: begin
          if (aw_hs) aw_done_q <= 1'b1;
          if (w_hs) begin
            wbeat_idx_q <= wbeat_idx_q + 1'b1;
            if (wbeat_last) w_done_q <= 1'b1;
          end
          if ((aw_done_q || aw_hs) &&
              (w_done_q || (w_hs && wbeat_last))) begin
            wphase_q <= WWait;
            wphase_addr_q <= 1'b0;
            wphase_wait_q <= 1'b1;
          end
        end
        WWait: begin
          if (mst_resp_i.b_valid) begin
            werr_q <= mst_resp_i.b.resp[1];
            wphase_q <= InvalEn ? WInv : WDone;
            wphase_wait_q <= 1'b0;
            wphase_inv_q <= InvalEn;
            wphase_done_q <= !InvalEn;
            wrsp_left_q <= wburst_len_q;
          end
        end
        WInv: begin
          if (inval_ready_i) begin
            if (inval_done_i) begin
              wrsp_left_q <= wburst_len_q;
              if (inval_last_q) begin
                wphase_q <= WDone;
                wphase_inv_q <= 1'b0;
                wphase_done_q <= 1'b1;
              end else begin
                inval_off_q <= inval_off_next;
                inval_last_q <= (inval_off_next == inval_end_q);
              end
            end else begin
              wphase_q <= WInvWait;
              wphase_inv_q <= 1'b0;
            end
          end
        end
        WInvWait: begin
          if (inval_done_i) begin
            wrsp_left_q <= wburst_len_q;
            if (inval_last_q) begin
              wphase_q <= WDone;
              wphase_done_q <= 1'b1;
            end else begin
              inval_off_q <= inval_off_next;
              inval_last_q <= (inval_off_next == inval_end_q);
              wphase_q <= WInv;
              wphase_inv_q <= 1'b1;
            end
          end
        end
        WDone: begin
          if (wrsp_left_q <= 4'd1) begin
            wphase_q <= WIdle;
            wphase_done_q <= 1'b0;
            wphase_idle_q <= 1'b1;
          end else begin
            wrsp_left_q <= wrsp_left_q - 1'b1;
          end
        end
        default: begin
          wphase_q <= WIdle;
          wphase_idle_q <= 1'b1;
          wphase_addr_q <= 1'b0;
          wphase_wait_q <= 1'b0;
          wphase_inv_q <= 1'b0;
          wphase_done_q <= 1'b0;
        end
      endcase
    end
  end

endmodule
