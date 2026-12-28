// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-035 split-ring engine for queue 0 of one ST-034 transport.
module g6lc_storamic_virtio_ring #(
  parameter int unsigned MaxSegs = 8,
  parameter int unsigned QueueNumMax = 128,
  localparam int unsigned SegW = $clog2(MaxSegs + 1)
) (
  input logic clk_i,
  input logic rst_ni,
  input logic queue_ready_i,
  input logic [15:0] queue_num_i,
  input logic [63:0] queue_desc_i,
  input logic [63:0] queue_driver_i,
  input logic [63:0] queue_device_i,
  input logic driver_ok_i,
  input logic notify_i,
  input logic quiesce_i,
  output logic quiesced_o,
  output logic quiesce_error_o,
  input logic reset_pending_i,
  input logic [7:0] reset_epoch_i,
  output logic dma_idle_o,
  output logic job_idle_o,
  output logic used_event_o,
  output logic ring_fault_o,
  input logic [63:0] dma_base_i,
  input logic [63:0] dma_size_i,
  output logic dma_req_o,
  input logic dma_gnt_i,
  output logic dma_we_o,
  output logic [63:0] dma_addr_o,
  output logic [63:0] dma_wdata_o,
  output logic [7:0] dma_be_o,
  input logic dma_rvalid_i,
  input logic [63:0] dma_rdata_i,
  input logic dma_err_i,
  output logic req_valid_o,
  input logic req_ready_i,
  output logic [15:0] req_head_o,
  output logic [SegW-1:0] req_nsegs_o,
  output logic [MaxSegs-1:0][63:0] req_seg_addr_o,
  output logic [MaxSegs-1:0][31:0] req_seg_len_o,
  output logic [MaxSegs-1:0] req_seg_write_o,
  input logic rsp_valid_i,
  input logic [31:0] rsp_written_len_i,
  input logic rsp_fault_i
);
  if (MaxSegs < 2 || QueueNumMax < 1 || QueueNumMax > 32768 ||
      (QueueNumMax & (QueueNumMax - 1)) != 0) begin : gen_param_guard
    // pragma translate_off
    initial $fatal(1, "STORAMIC_VIRTIO_RING_PARAM");
    // pragma translate_on
  end

  typedef enum logic [3:0] {
    SIdle, SAvailIdx, SHead, SDescA, SDescB, SHandoff, SWaitRsp,
    SUsedLo, SUsedHi, SUsedIdx, SDead
  } state_t;

  localparam logic [15:0] FNext = 16'h1, FWrite = 16'h2, FIndirect = 16'h4;

  state_t state_q;
  logic pend_q, out_q, we_q;
  logic [63:0] addr_q, wdata_q;
  logic [7:0]  be_q;
  logic [1:0]  shift_q;
  logic notify_pend_q;
  logic [7:0]  epoch_q;
  logic [15:0] last_avail_q, used_idx_q, head_q, desc_i_q, count_q;
  logic [63:0] daddr_q;
  logic [SegW-1:0] nseg_q;
  logic seen_write_q;
  logic [MaxSegs-1:0][63:0] seg_addr_q;
  logic [MaxSegs-1:0][31:0] seg_len_q;
  logic [MaxSegs-1:0] seg_wr_q;
  logic [31:0] wlen_q;
  logic used_event_q, fault_q;

  wire active = driver_ok_i && queue_ready_i && !reset_pending_i;
  wire [15:0] qmask = queue_num_i - 16'd1;

  // A136 pre-registered `win_end_q`, `avail_idx_a_q`, `avail_ring_a_q`,
  // `used_elem_a_q`, `used_idx_a_q`! Queue pointers only change while
  // `!queue_ready_i` (before `active` can rise) and `last_avail_q`/`used_idx_q`
  // only advance in `SUsedIdx` (>=2 cycles before `SAvailIdx`/`SWaitRsp` read
  // `avail_ring_a_q`/`used_elem_a_q`!). Removes the first 64-bit adder stage
  // ahead of `in_window` at zero latency change!
  wire [64:0] win_end_c = {1'b0, dma_base_i} + {1'b0, dma_size_i};
  wire [15:0] last_avail_nxt = (reset_epoch_i != epoch_q) ? 16'd0 : (last_avail_q + 16'd1);
  wire [15:0] used_idx_nxt   = (reset_epoch_i != epoch_q) ? 16'd0 : (used_idx_q + 16'd1);
  wire        idx_step_ev;

  logic [63:0] avail_idx_a, avail_ring_a, used_elem_a, used_idx_a;
  wire  [15:0] la_for_ring = idx_step_ev ? last_avail_nxt : ((reset_epoch_i != epoch_q) ? 16'd0 : last_avail_q);
  wire  [15:0] ui_for_ring = idx_step_ev ? used_idx_nxt   : ((reset_epoch_i != epoch_q) ? 16'd0 : used_idx_q);
  wire  [63:0] avail_idx_c  = queue_driver_i + 64'd2;
  wire  [63:0] avail_ring_c = queue_driver_i + ({47'h0, la_for_ring & qmask, 1'b0} + 64'd4);
  wire  [63:0] used_elem_c  = queue_device_i + ({45'h0, ui_for_ring & qmask, 3'b000} + 64'd4);
  wire  [63:0] used_idx_c   = queue_device_i + 64'd2;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ring_addr_pre
    if (!rst_ni) begin
      avail_idx_a  <= '0;
      avail_ring_a <= '0;
      used_elem_a  <= '0;
      used_idx_a   <= '0;
    end else begin
      avail_idx_a  <= avail_idx_c;
      avail_ring_a <= avail_ring_c;
      used_elem_a  <= used_elem_c;
      used_idx_a   <= used_idx_c;
    end
  end

  // Window check helper without FunctionTiming overhead (inline wires per site).
  wire avail_idx_win_ok  = ({1'b0, avail_idx_a  & ~64'h7} >= {1'b0, dma_base_i}) &&
                           (({1'b0, avail_idx_a  & ~64'h7} + 65'd8) <= win_end_c);
  wire avail_ring_win_ok = ({1'b0, avail_ring_a & ~64'h7} >= {1'b0, dma_base_i}) &&
                           (({1'b0, avail_ring_a & ~64'h7} + 65'd8) <= win_end_c);
  wire used_elem_win_ok  = ({1'b0, used_elem_a  & ~64'h7} >= {1'b0, dma_base_i}) &&
                           (({1'b0, used_elem_a  & ~64'h7} + (used_elem_a[2] ? 65'd16 : 65'd8)) <= win_end_c);
  wire used_idx_win_ok   = ({1'b0, used_idx_a   & ~64'h7} >= {1'b0, dma_base_i}) &&
                           (({1'b0, used_idx_a   & ~64'h7} + 65'd8) <= win_end_c);

  // Explicit 4:1 16-bit lane mux (replaces dynamic `16*s +: 16` shift!).
  logic [15:0] rdata_f16;
  always_comb begin : p_f16
    unique case (shift_q)
      2'd0: rdata_f16 = dma_rdata_i[15:0];
      2'd1: rdata_f16 = dma_rdata_i[31:16];
      2'd2: rdata_f16 = dma_rdata_i[47:32];
      2'd3: rdata_f16 = dma_rdata_i[63:48];
    endcase
  end

  wire [31:0] d_len   = dma_rdata_i[31:0];
  wire [15:0] d_flags = dma_rdata_i[47:32];
  wire [15:0] d_next  = dma_rdata_i[63:48];

  assign dma_req_o       = pend_q;
  assign dma_we_o        = we_q;
  assign dma_addr_o      = addr_q;
  assign dma_wdata_o     = wdata_q;
  assign dma_be_o        = be_q;
  assign dma_idle_o      = !pend_q && !out_q;
  assign job_idle_o      = rst_ni && (state_q == SIdle) && dma_idle_o;
  assign quiesce_error_o = quiesce_i && ((state_q == SDead) || reset_pending_i || (reset_epoch_i != epoch_q));
  assign quiesced_o      = rst_ni && quiesce_i && (state_q == SIdle) && dma_idle_o && !quiesce_error_o;
  assign used_event_o    = used_event_q;
  assign ring_fault_o    = fault_q;
  assign req_valid_o     = (state_q == SHandoff) && !reset_pending_i;
  assign req_head_o      = head_q;
  assign req_nsegs_o     = nseg_q;
  assign req_seg_addr_o  = seg_addr_q;
  assign req_seg_len_o   = seg_len_q;
  assign req_seg_write_o = seg_wr_q;

  wire rsp_beat    = out_q && dma_rvalid_i;
  wire epoch_chg   = !reset_pending_i && (reset_epoch_i != epoch_q);
  wire normal_step = !reset_pending_i && (reset_epoch_i == epoch_q);
  assign idx_step_ev = normal_step && (state_q == SUsedIdx) && rsp_beat && !dma_err_i;

  wire [63:0] desc_head_addr_w = queue_desc_i + {44'h0, rdata_f16, 4'h0};
  wire [63:0] desc_next_addr_w = queue_desc_i + {44'h0, d_next, 4'h0};
  wire desc_head_win_ok = ({1'b0, desc_head_addr_w} >= {1'b0, dma_base_i}) &&
                          (({1'b0, desc_head_addr_w} + 65'd16) <= win_end_c);
  wire desc_next_win_ok = ({1'b0, desc_next_addr_w} >= {1'b0, dma_base_i}) &&
                          (({1'b0, desc_next_addr_w} + 65'd16) <= win_end_c);
  wire daddr_seg_win_ok = ({1'b0, daddr_q} >= {1'b0, dma_base_i}) &&
                          (({1'b0, daddr_q} + {33'h0, d_len}) <= win_end_c);

  wire d_len_z      = (d_len[15:0] == 16'd0) && (d_len[31:16] == 16'd0);
  wire sdescb_bad_w = dma_err_i || ((d_flags & FIndirect) != 16'h0) || d_len_z ||
                      (((d_flags & FWrite) == 16'h0) && seen_write_q) ||
                      (int'(nseg_q) >= int'(MaxSegs)) || !daddr_seg_win_ok;
  wire seg_push_ev  = normal_step && (state_q == SDescB) && rsp_beat && !sdescb_bad_w;

  for (genvar si = 0; si < MaxSegs; si++) begin : gen_seg_row
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        seg_addr_q[si] <= '0;
        seg_len_q[si]  <= '0;
        seg_wr_q[si]   <= 1'b0;
      end else if (seg_push_ev && (nseg_q == SegW'(si))) begin
        seg_addr_q[si] <= daddr_q;
        seg_len_q[si]  <= d_len;
        seg_wr_q[si]   <= (d_flags & FWrite) != 16'h0;
      end
    end
  end

  // Explicit 4:1 lane formatting for used_idx writeback (zero dynamic barrel shift).
  logic [7:0]  uidx_be_w;
  logic [63:0] uidx_wdata_w;
  wire  [15:0] uidx_p1 = used_idx_q + 16'd1;
  always_comb begin : p_uidx_fmt
    unique case (used_idx_a[2:1])
      2'd0: begin uidx_be_w = 8'h03; uidx_wdata_w = {48'h0, uidx_p1};        end
      2'd1: begin uidx_be_w = 8'h0C; uidx_wdata_w = {32'h0, uidx_p1, 16'h0}; end
      2'd2: begin uidx_be_w = 8'h30; uidx_wdata_w = {16'h0, uidx_p1, 32'h0}; end
      2'd3: begin uidx_be_w = 8'hC0; uidx_wdata_w = {uidx_p1, 48'h0};        end
    endcase
  end

  // H-PT1 Domain 1: Ring indices & epoch
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ring_idx
    if (!rst_ni) begin
      epoch_q      <= '0;
      last_avail_q <= '0;
      used_idx_q   <= '0;
    end else if (epoch_chg) begin
      epoch_q      <= reset_epoch_i;
      last_avail_q <= '0;
      used_idx_q   <= '0;
    end else if (idx_step_ev) begin
      last_avail_q <= last_avail_q + 16'd1;
      used_idx_q   <= uidx_p1;
    end
  end

  // H-PT1 Domain 2: Narrow descriptor chain walk metadata + isolated byte-sliced
  // `daddr_q` and `wlen_q` (removes 65-bit `desc_head_win_ok` else-if guard from `daddr_q`!)
  wire daddr_cap_ev = normal_step && (state_q == SDescA) && rsp_beat && !dma_err_i;
  wire wlen_cap_ev  = normal_step && (state_q == SWaitRsp) && rsp_valid_i && !rsp_fault_i &&
                      used_elem_win_ok && used_idx_win_ok;

  for (genvar b = 0; b < 8; b++) begin : gen_daddr_b
    logic dc_b;
    assign dc_b = daddr_cap_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_da_b
      if (!rst_ni)   daddr_q[b*8 +: 8] <= '0;
      else if (dc_b) daddr_q[b*8 +: 8] <= dma_rdata_i[b*8 +: 8];
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_wlen_b
    logic wc_b;
    assign wc_b = wlen_cap_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wl_b
      if (!rst_ni)   wlen_q[b*8 +: 8] <= '0;
      else if (wc_b) wlen_q[b*8 +: 8] <= rsp_written_len_i[b*8 +: 8];
    end
  end

  wire shead_ok_ev = normal_step && (state_q == SHead) && rsp_beat && !dma_err_i &&
                     (rdata_f16 < queue_num_i) && desc_head_win_ok;
  wire sdescb_nxt_ev = seg_push_ev && ((d_flags & FNext) != 16'h0) &&
                       (d_next < queue_num_i) && (count_q < queue_num_i) && desc_next_win_ok;
  wire [15:0] count_p1_w = count_q + 16'd1;

  for (genvar b = 0; b < 2; b++) begin : gen_desc16_b
    logic sh_b, sn_b;
    assign sh_b = shead_ok_ev;
    assign sn_b = sdescb_nxt_ev;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_hd_b
      if (!rst_ni)   head_q[b*8 +: 8] <= '0;
      else if (sh_b) head_q[b*8 +: 8] <= rdata_f16[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_di_b
      if (!rst_ni)   desc_i_q[b*8 +: 8] <= '0;
      else if (sh_b) desc_i_q[b*8 +: 8] <= rdata_f16[b*8 +: 8];
      else if (sn_b) desc_i_q[b*8 +: 8] <= d_next[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ct_b
      if (!rst_ni)   count_q[b*8 +: 8] <= '0;
      else if (sh_b) count_q[b*8 +: 8] <= (b == 0) ? 8'd1 : 8'd0;
      else if (sn_b) count_q[b*8 +: 8] <= count_p1_w[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_desc_meta
    if (!rst_ni) begin
      nseg_q <= '0; seen_write_q <= 1'b0;
    end else if (shead_ok_ev) begin
      nseg_q <= '0; seen_write_q <= 1'b0;
    end else if (seg_push_ev) begin
      nseg_q <= nseg_q + 1'b1;
      if ((d_flags & FWrite) != 16'h0) seen_write_q <= 1'b1;
    end
  end

  // H-PT1 Domain 3: DMA port address/data/be + narrow FSM
  wire [63:0] addr_p8_w = addr_q + 64'd8;
  logic       addr_we_c;
  logic [63:0] addr_nxt_c, wdata_nxt_c;
  logic        wdata_we_c;

  always_comb begin : p_dma_nxt
    addr_we_c   = 1'b0;
    addr_nxt_c  = addr_q;
    wdata_we_c  = 1'b0;
    wdata_nxt_c = '0;
    if (normal_step) begin
      unique case (state_q)
        SIdle: if (active && !quiesce_i && (notify_pend_q || notify_i) && !out_q && avail_idx_win_ok) begin
          addr_we_c  = 1'b1; addr_nxt_c = avail_idx_a & ~64'h7;
          wdata_we_c = 1'b1; wdata_nxt_c = '0;
        end
        SAvailIdx: if (rsp_beat && !dma_err_i && !quiesce_i && (rdata_f16 != last_avail_q) && avail_ring_win_ok) begin
          addr_we_c = 1'b1; addr_nxt_c = avail_ring_a & ~64'h7;
        end
        SHead: if (rsp_beat && !dma_err_i && (rdata_f16 < queue_num_i) && desc_head_win_ok) begin
          addr_we_c = 1'b1; addr_nxt_c = desc_head_addr_w;
        end
        SDescA: if (rsp_beat && !dma_err_i) begin
          addr_we_c = 1'b1; addr_nxt_c = addr_p8_w;
        end
        SDescB: if (rsp_beat && !sdescb_bad_w && ((d_flags & FNext) != 16'h0) &&
                    (d_next < queue_num_i) && (count_q < queue_num_i) && desc_next_win_ok) begin
          addr_we_c = 1'b1; addr_nxt_c = desc_next_addr_w;
        end
        SWaitRsp: if (rsp_valid_i && !rsp_fault_i && used_elem_win_ok && used_idx_win_ok) begin
          addr_we_c   = 1'b1; addr_nxt_c  = used_elem_a & ~64'h7;
          wdata_we_c  = 1'b1; wdata_nxt_c = used_elem_a[2] ? {16'h0, head_q, 32'h0} : {rsp_written_len_i, 16'h0, head_q};
        end
        SUsedLo: if (rsp_beat && !dma_err_i) begin
          addr_we_c   = 1'b1; addr_nxt_c  = used_elem_a[2] ? addr_p8_w : (used_idx_a & ~64'h7);
          wdata_we_c  = 1'b1; wdata_nxt_c = used_elem_a[2] ? {32'h0, wlen_q} : uidx_wdata_w;
        end
        SUsedHi: if (rsp_beat && !dma_err_i) begin
          addr_we_c   = 1'b1; addr_nxt_c  = used_idx_a & ~64'h7;
          wdata_we_c  = 1'b1; wdata_nxt_c = uidx_wdata_w;
        end
        SUsedIdx: if (rsp_beat && !dma_err_i) begin
          wdata_we_c = 1'b1; wdata_nxt_c = '0;
          if (!quiesce_i) begin
            addr_we_c = 1'b1; addr_nxt_c = avail_idx_a & ~64'h7;
          end
        end
        default: ;
      endcase
    end
  end

  for (genvar b = 0; b < 8; b++) begin : gen_ring_dma_b
    logic aw_b, ww_b;
    assign aw_b = addr_we_c;
    assign ww_b = wdata_we_c;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ad_b
      if (!rst_ni)   addr_q[b*8 +: 8] <= '0;
      else if (aw_b) addr_q[b*8 +: 8] <= addr_nxt_c[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wd_b
      if (!rst_ni)   wdata_q[b*8 +: 8] <= '0;
      else if (ww_b) wdata_q[b*8 +: 8] <= wdata_nxt_c[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q <= SIdle;
      pend_q <= 1'b0; out_q <= 1'b0; we_q <= 1'b0;
      be_q <= '0; shift_q <= '0;
      notify_pend_q <= 1'b0;
      used_event_q <= 1'b0; fault_q <= 1'b0;
    end else begin
      used_event_q <= 1'b0;
      fault_q      <= 1'b0;
      if (notify_i) notify_pend_q <= 1'b1;
      if (pend_q && dma_gnt_i) begin pend_q <= 1'b0; out_q <= 1'b1; end
      if (rsp_beat) out_q <= 1'b0;

      if (reset_pending_i) begin
        if (!(pend_q && dma_gnt_i)) pend_q <= 1'b0;
        if (state_q != SDead) state_q <= SIdle;
      end else if (epoch_chg) begin
        notify_pend_q <= notify_i;
        state_q       <= SIdle;
      end else begin
        unique case (state_q)
          SIdle: if (active && !quiesce_i && (notify_pend_q || notify_i) && !out_q) begin
            notify_pend_q <= 1'b0;
            if (!avail_idx_win_ok) begin fault_q <= 1'b1; state_q <= SDead; end
            else begin
              pend_q <= 1'b1; we_q <= 1'b0; be_q <= '0;
              shift_q <= avail_idx_a[2:1]; state_q <= SAvailIdx;
            end
          end
          SAvailIdx: if (rsp_beat) begin
            if (dma_err_i) begin fault_q <= 1'b1; state_q <= SDead; end
            else if (quiesce_i) begin notify_pend_q <= 1'b1; state_q <= SIdle; end
            else if (rdata_f16 == last_avail_q) state_q <= SIdle;
            else if (!avail_ring_win_ok) begin fault_q <= 1'b1; state_q <= SDead; end
            else begin
              pend_q <= 1'b1; shift_q <= avail_ring_a[2:1]; state_q <= SHead;
            end
          end
          SHead: if (rsp_beat) begin
            if (dma_err_i || (rdata_f16 >= queue_num_i) || !desc_head_win_ok) begin
              fault_q <= 1'b1; state_q <= SDead;
            end else begin
              pend_q <= 1'b1; state_q <= SDescA;
            end
          end
          SDescA: if (rsp_beat) begin
            if (dma_err_i) begin fault_q <= 1'b1; state_q <= SDead; end
            else begin pend_q <= 1'b1; state_q <= SDescB; end
          end
          SDescB: if (rsp_beat) begin
            if (sdescb_bad_w) begin fault_q <= 1'b1; state_q <= SDead; end
            else if ((d_flags & FNext) == 16'h0) state_q <= SHandoff;
            else if ((d_next >= queue_num_i) || (count_q >= queue_num_i) || !desc_next_win_ok) begin
              fault_q <= 1'b1; state_q <= SDead;
            end else begin
              pend_q <= 1'b1; state_q <= SDescA;
            end
          end
          SHandoff: if (req_ready_i) state_q <= SWaitRsp;
          SWaitRsp: if (rsp_valid_i) begin
            if (rsp_fault_i || !used_elem_win_ok || !used_idx_win_ok) begin
              fault_q <= 1'b1; state_q <= SDead;
            end else begin
              pend_q <= 1'b1; we_q <= 1'b1;
              be_q   <= used_elem_a[2] ? 8'hF0 : 8'hFF;
              state_q <= SUsedLo;
            end
          end
          SUsedLo: if (rsp_beat) begin
            if (dma_err_i) begin fault_q <= 1'b1; state_q <= SDead; end
            else if (used_elem_a[2]) begin
              pend_q <= 1'b1; be_q <= 8'h0F; state_q <= SUsedHi;
            end else begin
              pend_q <= 1'b1; be_q <= uidx_be_w; state_q <= SUsedIdx;
            end
          end
          SUsedHi: if (rsp_beat) begin
            if (dma_err_i) begin fault_q <= 1'b1; state_q <= SDead; end
            else begin pend_q <= 1'b1; be_q <= uidx_be_w; state_q <= SUsedIdx; end
          end
          SUsedIdx: if (rsp_beat) begin
            if (dma_err_i) begin fault_q <= 1'b1; state_q <= SDead; end
            else begin
              used_event_q <= 1'b1;
              we_q <= 1'b0; be_q <= '0;
              if (quiesce_i) begin notify_pend_q <= 1'b1; state_q <= SIdle; end
              else begin
                pend_q <= 1'b1; shift_q <= avail_idx_a[2:1]; state_q <= SAvailIdx;
              end
            end
          end
          SDead: ;
          default: state_q <= SIdle;
        endcase
      end
    end
  end
endmodule
