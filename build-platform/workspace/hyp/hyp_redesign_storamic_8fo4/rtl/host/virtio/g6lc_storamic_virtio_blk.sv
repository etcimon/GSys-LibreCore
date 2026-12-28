// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-036 virtio-blk backend (contract: architecture/virtio-mmio.md).
module g6lc_storamic_virtio_blk #(
  parameter int unsigned MaxSegs = 8,
  localparam int unsigned SegW = $clog2(MaxSegs + 1)
) (
  input logic clk_i,
  input logic rst_ni,
  input logic reset_pending_i,
  output logic job_idle_o,
  output logic idle_o,
  input logic req_valid_i,
  output logic req_ready_o,
  input logic [SegW-1:0] req_nsegs_i,
  input logic [MaxSegs-1:0][63:0] req_seg_addr_i,
  input logic [MaxSegs-1:0][31:0] req_seg_len_i,
  input logic [MaxSegs-1:0] req_seg_write_i,
  output logic rsp_valid_o,
  output logic [31:0] rsp_written_len_o,
  output logic rsp_fault_o,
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
  input logic store_ready_i,
  input logic [63:0] capacity_i,
  input logic [159:0] serial_i,
  output logic st_req_o,
  input logic st_gnt_i,
  output logic st_we_o,
  output logic [63:0] st_addr_o,
  output logic [63:0] st_wdata_o,
  output logic [7:0] st_be_o,
  input logic st_rvalid_i,
  input logic [63:0] st_rdata_i,
  input logic st_err_i,
  input logic flush_en_i,
  output logic st_flush_req_o,
  input logic st_flush_ack_i,
  input logic st_flush_err_i
);
  if (MaxSegs < 2) begin : gen_param_guard
    // pragma translate_off
    initial $fatal(1, "STORAMIC_VIRTIO_BLK_PARAM");
    // pragma translate_on
  end

  localparam logic [7:0]  StOk = 8'd0, StIoErr = 8'd1, StUnsupp = 8'd2;
  localparam logic [31:0] TIn = 32'd0, TOut = 32'd1, TFlush = 32'd4, TGetId = 32'd8;
  localparam logic [64:0] StoreSectorLimit = 65'd1 << 55;

  typedef enum logic [3:0] {
    SIdle, SHdr, SParse, SCheck, SInRd, SInWr, SOutRd, SOutWr, SId, SStatus, SRsp,
    SFault, SDrain, SFlush
  } state_t;

  state_t state_q;
  logic [SegW-1:0] nsegs_q, seg_q, last_q;
  logic [MaxSegs-1:0][63:0] saddr_q;
  logic [MaxSegs-1:0][31:0] slen_q;
  logic [MaxSegs-1:0]       swr_q;
  logic [63:0] hdr_w_q [3];
  logic [1:0]  hbeat_q, hbeats_q;
  logic [31:0] type_q;
  logic [63:0] sector_q;
  logic [31:0] off_q;
  logic [63:0] st_off_q;
  logic [7:0]  status_q;
  logic [31:0] wlen_q, total_q;
  logic dpend_q, dout_q, dwe_q, spend_q, sout_q, swe_q;
  logic [63:0] daddr_q, dwdata_q, saddr_st_q, swdata_q;
  logic [7:0]  dbe_q;
  logic rsp_q, rsp_fault_q, flush_q;

  assign idle_o            = !dpend_q && !dout_q && !spend_q && !sout_q && !flush_q;
  assign job_idle_o        = rst_ni && (state_q == SIdle) && idle_o && !rsp_q;
  assign st_flush_req_o    = flush_q;
  assign req_ready_o       = (state_q == SIdle) && !reset_pending_i && idle_o;
  assign rsp_valid_o       = rsp_q;
  assign rsp_written_len_o = wlen_q;
  assign rsp_fault_o       = rsp_fault_q;
  assign dma_req_o         = dpend_q;
  assign dma_we_o          = dwe_q;
  assign dma_addr_o        = daddr_q;
  assign dma_wdata_o       = dwdata_q;
  assign dma_be_o          = dbe_q;
  assign st_req_o          = spend_q;
  assign st_we_o           = swe_q;
  assign st_addr_o         = saddr_st_q;
  assign st_wdata_o        = swdata_q;
  assign st_be_o           = 8'hFF;

  wire [64:0] win_sum = {1'b0, dma_base_i} + {1'b0, dma_size_i};
  wire [64:0] win_end = win_sum[64] ? {1'b1, 64'h0} : win_sum;

  wire drsp = dout_q  && dma_rvalid_i;
  wire srsp = sout_q  && st_rvalid_i;

  // One-hot gather for incoming last segment (`req_nsegs_i - 1`) in SIdle:
  // avoids dynamic `req_seg_addr_i[req_nsegs_i - 1]` 512-bit mux!
  logic [MaxSegs-1:0] req_last_oh;
  for (genvar i = 0; i < MaxSegs; i++) begin : gen_rlo
    assign req_last_oh[i] = (req_nsegs_i == SegW'(i + 1));
  end
  logic [63:0] req_last_addr;
  logic [31:0] req_last_len;
  logic        req_last_wr;
  for (genvar b = 0; b < 64; b++) begin : gen_rla_col
    logic [MaxSegs-1:0] col;
    for (genvar i = 0; i < MaxSegs; i++) begin : gen_e
      assign col[i] = req_last_oh[i] & req_seg_addr_i[i][b];
    end
    assign req_last_addr[b] = |col;
  end
  for (genvar b = 0; b < 32; b++) begin : gen_rll_col
    logic [MaxSegs-1:0] col;
    for (genvar i = 0; i < MaxSegs; i++) begin : gen_e
      assign col[i] = req_last_oh[i] & req_seg_len_i[i][b];
    end
    assign req_last_len[b] = |col;
  end
  assign req_last_wr = |(req_last_oh & req_seg_write_i);

  // Header & status window checks in SIdle:
  // Note: hdr spans [hdr_a0 .. hdr_a0 + (aligned ? 16 : 24)]; since hdr_a0 <= 2^64-8,
  // checking `hdr_a0 >= dma_base_i` once and `(hdr_a0 + (aligned ? 16 : 24)) <= win_end`
  // is 100% IDENTICAL to checking +8, +16, and +24 separately (collapses 3x 65b adds -> 1x!).
  wire [64:0] hdr_a0      = {1'b0, req_seg_addr_i[0] & ~64'h7};
  wire [64:0] hdr_end_req = hdr_a0 + ((req_seg_addr_i[0][2:0] == 3'd0) ? 65'd16 : 65'd24);
  wire        hdr_win_ok  = (hdr_a0 >= {1'b0, dma_base_i}) && (hdr_end_req <= win_end);
  wire [64:0] st_a0       = {1'b0, req_last_addr & ~64'h7};
  wire        st_win_ok   = (st_a0  >= {1'b0, dma_base_i}) && ((st_a0 + 65'd8) <= win_end);
  wire        req_len_last_z = (req_last_len[15:0] == 16'd0) && (req_last_len[31:16] == 16'd0);
  wire        sidle_bad   = (req_nsegs_i < SegW'(2)) || (int'(req_nsegs_i) > MaxSegs) ||
                            req_seg_write_i[0] || (req_seg_len_i[0] < 32'd16) ||
                            !req_last_wr || req_len_last_z || !hdr_win_ok || !st_win_ok;

  // Explicit 8-way byte-offset mux for `hdr_bytes` (replaces 192-bit barrel shift!).
  wire [191:0] hdr_flat = {hdr_w_q[2], hdr_w_q[1], hdr_w_q[0]};
  logic [127:0] hdr_bytes;
  always_comb begin : p_hdr_align
    unique case (saddr_q[0][2:0])
      3'd0: hdr_bytes = hdr_flat[127:0];
      3'd1: hdr_bytes = hdr_flat[135:8];
      3'd2: hdr_bytes = hdr_flat[143:16];
      3'd3: hdr_bytes = hdr_flat[151:24];
      3'd4: hdr_bytes = hdr_flat[159:32];
      3'd5: hdr_bytes = hdr_flat[167:40];
      3'd6: hdr_bytes = hdr_flat[175:48];
      3'd7: hdr_bytes = hdr_flat[183:56];
    endcase
  end

  logic dir_ok, align_ok, ok_len, win_ok;
  logic [39:0] data_total;
  logic [64:0] end_sector;
  g6lc_storamic_virtio_segchk #(
    .MaxSegs(MaxSegs), .SegW(SegW)
  ) i_segchk (
    .clk_i, .rst_ni,
    .last_i(last_q), .saddr_i(saddr_q), .slen_i(slen_q), .swr_i(swr_q),
    .dma_base_i(dma_base_i), .win_end_i(win_end),
    .type_i(type_q), .sector_i(sector_q),
    .data_total_o(data_total), .align_ok_o(align_ok), .win_ok_o(win_ok),
    .dir_ok_o(dir_ok), .ok_len_o(ok_len), .end_sector_o(end_sector)
  );

  wire id_ok = (last_q == SegW'(2)) && swr_q[1] && (slen_q[1] >= 32'd20) &&
               (saddr_q[1][2:0] == 3'd0) && ({1'b0, saddr_q[1]} >= {1'b0, dma_base_i}) &&
               (({1'b0, saddr_q[1]} + 65'd24) <= win_end);

  // One-hot gathers for `saddr_q[seg_q]`, `slen_q[seg_q]`, `saddr_q[seg_p1_w]`, `saddr_q[last_q]`
  wire [SegW-1:0] seg_p1_w = seg_q + 1'b1;
  logic [MaxSegs-1:0] cur_oh, nxt_oh, lst_oh;
  for (genvar i = 0; i < MaxSegs; i++) begin : gen_seg_oh
    assign cur_oh[i] = (seg_q    == SegW'(i));
    assign nxt_oh[i] = (seg_p1_w == SegW'(i));
    assign lst_oh[i] = (last_q   == SegW'(i));
  end
  logic [63:0] cur_saddr_w, nxt_saddr_w, lst_saddr_w;
  logic [31:0] cur_slen_w;
  for (genvar b = 0; b < 64; b++) begin : gen_sad_col
    logic [MaxSegs-1:0] cc, nc, lc;
    for (genvar i = 0; i < MaxSegs; i++) begin : gen_e
      assign cc[i] = cur_oh[i] & saddr_q[i][b];
      assign nc[i] = nxt_oh[i] & saddr_q[i][b];
      assign lc[i] = lst_oh[i] & saddr_q[i][b];
    end
    assign cur_saddr_w[b] = |cc;
    assign nxt_saddr_w[b] = |nc;
    assign lst_saddr_w[b] = |lc;
  end
  for (genvar b = 0; b < 32; b++) begin : gen_sln_col
    logic [MaxSegs-1:0] cc;
    for (genvar i = 0; i < MaxSegs; i++) begin : gen_e
      assign cc[i] = cur_oh[i] & slen_q[i][b];
    end
    assign cur_slen_w[b] = |cc;
  end

  wire [31:0] off_p8_w       = off_q + 32'd8;
  wire        seg_has_more_w = (off_p8_w < cur_slen_w);
  wire        more_beats_w   = seg_has_more_w || (seg_p1_w < last_q);
  wire [63:0] st_off_p8_w    = st_off_q + 64'd8;
  wire [63:0] daddr_p8_w     = daddr_q + 64'd8;
  wire [63:0] in_wr_addr_w   = cur_saddr_w + {32'h0, off_q};

  // Explicit 8-way status byte lane formatter (zero dynamic shift).
  logic [7:0]  st_dbe_w;
  logic [63:0] st_dwdata_w;
  always_comb begin : p_st_fmt
    st_dbe_w    = 8'h01 << lst_saddr_w[2:0];
    st_dwdata_w = '0;
    unique case (lst_saddr_w[2:0])
      3'd0: st_dwdata_w[7:0]   = status_q;
      3'd1: st_dwdata_w[15:8]  = status_q;
      3'd2: st_dwdata_w[23:16] = status_q;
      3'd3: st_dwdata_w[31:24] = status_q;
      3'd4: st_dwdata_w[39:32] = status_q;
      3'd5: st_dwdata_w[47:40] = status_q;
      3'd6: st_dwdata_w[55:48] = status_q;
      3'd7: st_dwdata_w[63:56] = status_q;
    endcase
  end

  // H-PT1 Domain 1: Unconditional 776-bit segment table capture on SIdle accept!
  // (`SFault` never reads `saddr_q`/`slen_q`/`swr_q`, so `sidle_bad` never needs
  // to fan across those 776 flops!)
  wire req_acc_ev = !reset_pending_i && (state_q == SIdle) && req_valid_i && req_ready_o;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_seg_cap
    if (!rst_ni) begin
      nsegs_q <= '0;
      last_q  <= '0;
      saddr_q <= '0;
      slen_q  <= '0;
      swr_q   <= '0;
    end else if (req_acc_ev) begin
      nsegs_q <= req_nsegs_i;
      last_q  <= req_nsegs_i - 1'b1;
      saddr_q <= req_seg_addr_i;
      slen_q  <= req_seg_len_i;
      swr_q   <= req_seg_write_i;
    end
  end

  // H-PT1 Domain 2: Static 3-word header capture (`hdr_w_q[0..2]`) & parsed header
  for (genvar hw = 0; hw < 3; hw++) begin : gen_hdr_w
    wire hw_en = !reset_pending_i && (state_q == SHdr) && drsp && !dma_err_i && (hbeat_q == 2'(hw));
    for (genvar b = 0; b < 8; b++) begin : gen_hb
      logic en_b;
      assign en_b = hw_en;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_hb
        if (!rst_ni)   hdr_w_q[hw][b*8 +: 8] <= '0;
        else if (en_b) hdr_w_q[hw][b*8 +: 8] <= dma_rdata_i[b*8 +: 8];
      end
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hdr_parse
    if (!rst_ni) begin
      type_q <= '0; sector_q <= '0;
    end else if (!reset_pending_i && (state_q == SParse)) begin
      type_q   <= hdr_bytes[31:0];
      sector_q <= hdr_bytes[127:64];
    end
  end

  // Precomputed SCheck predicates
  wire is_tin    = (type_q[15:0] == TIn[15:0])    && (type_q[31:16] == TIn[31:16]);
  wire is_tout   = (type_q[15:0] == TOut[15:0])   && (type_q[31:16] == TOut[31:16]);
  wire is_tgetid = (type_q[15:0] == TGetId[15:0]) && (type_q[31:16] == TGetId[31:16]);
  wire is_tflush = (type_q[15:0] == TFlush[15:0]) && (type_q[31:16] == TFlush[31:16]);
  wire dtot_z    = (data_total[19:0] == 20'd0) && (data_total[39:20] == 20'd0);
  wire io_chk_bad= !dir_ok || !align_ok || !ok_len || !win_ok || !store_ready_i ||
                   (end_sector > {1'b0, capacity_i}) || (sector_q[63:55] != 9'd0) ||
                   (end_sector > StoreSectorLimit);
  wire port_quiet= !dout_q && !sout_q && !dpend_q && !spend_q;
  wire off_is0   = (off_q[15:0] == 16'd0) && (off_q[31:16] == 16'd0);
  wire off_is8   = (off_q[15:0] == 16'd8) && (off_q[31:16] == 16'd0);

  // H-PT1 Domain 3: Byte-sliced 64-bit DMA & Store port address/wdata flops
  logic        daddr_we_c, dwdata_we_c, saddr_we_c, swdata_we_c;
  logic [63:0] daddr_nxt_c, dwdata_nxt_c, saddr_nxt_c;

  always_comb begin : p_port_pay_nxt
    daddr_we_c   = 1'b0; daddr_nxt_c  = daddr_q;
    dwdata_we_c  = 1'b0; dwdata_nxt_c = '0;
    saddr_we_c   = 1'b0; saddr_nxt_c  = saddr_st_q;
    swdata_we_c  = 1'b0;
    if (!reset_pending_i) begin
      unique case (state_q)
        SIdle: if (req_valid_i && req_ready_o && !sidle_bad) begin
          daddr_we_c  = 1'b1; daddr_nxt_c  = req_seg_addr_i[0] & ~64'h7;
          dwdata_we_c = 1'b1; dwdata_nxt_c = '0;
        end
        SHdr: if (drsp && !dma_err_i && ((hbeat_q + 2'd1) != hbeats_q)) begin
          daddr_we_c = 1'b1; daddr_nxt_c = daddr_p8_w;
        end
        SCheck: begin
          if ((is_tin || is_tout) && !io_chk_bad && !dtot_z) begin
            if (is_tin) begin saddr_we_c = 1'b1; saddr_nxt_c = {sector_q[54:0], 9'h0}; end
            else        begin daddr_we_c = 1'b1; daddr_nxt_c = saddr_q[1]; end
          end else if (is_tgetid && id_ok) begin
            daddr_we_c  = 1'b1; daddr_nxt_c  = saddr_q[1];
            dwdata_we_c = 1'b1; dwdata_nxt_c = serial_i[63:0];
          end
        end
        SInRd: if (srsp && !st_err_i) begin
          daddr_we_c  = 1'b1; daddr_nxt_c  = in_wr_addr_w;
          dwdata_we_c = 1'b1; dwdata_nxt_c = st_rdata_i;
        end
        SInWr: if (drsp && !dma_err_i && more_beats_w) begin
          saddr_we_c = 1'b1; saddr_nxt_c = st_off_p8_w;
        end
        SOutRd: if (drsp && !dma_err_i) begin
          saddr_we_c  = 1'b1; saddr_nxt_c = st_off_q;
          swdata_we_c = 1'b1;
        end
        SOutWr: if (srsp && !st_err_i && more_beats_w) begin
          daddr_we_c = 1'b1; daddr_nxt_c = seg_has_more_w ? daddr_p8_w : nxt_saddr_w;
        end
        SId: if (drsp && !dma_err_i && (off_is0 || off_is8)) begin
          daddr_we_c  = 1'b1; daddr_nxt_c  = daddr_p8_w;
          dwdata_we_c = 1'b1; dwdata_nxt_c = off_is0 ? serial_i[127:64] : {32'h0, serial_i[159:128]};
        end
        SStatus: if (port_quiet) begin
          daddr_we_c  = 1'b1; daddr_nxt_c  = lst_saddr_w & ~64'h7;
          dwdata_we_c = 1'b1; dwdata_nxt_c = st_dwdata_w;
        end
        default: ;
      endcase
    end
  end

  for (genvar b = 0; b < 8; b++) begin : gen_vblk_pay_b
    logic da_b, dw_b, sa_b, sw_b;
    assign da_b = daddr_we_c;
    assign dw_b = dwdata_we_c;
    assign sa_b = saddr_we_c;
    assign sw_b = swdata_we_c;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_da_b
      if (!rst_ni)   daddr_q[b*8 +: 8] <= '0;
      else if (da_b) daddr_q[b*8 +: 8] <= daddr_nxt_c[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dw_b
      if (!rst_ni)   dwdata_q[b*8 +: 8] <= '0;
      else if (dw_b) dwdata_q[b*8 +: 8] <= dwdata_nxt_c[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sa_b
      if (!rst_ni)   saddr_st_q[b*8 +: 8] <= '0;
      else if (sa_b) saddr_st_q[b*8 +: 8] <= saddr_nxt_c[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sw_b
      if (!rst_ni)   swdata_q[b*8 +: 8] <= '0;
      else if (sw_b) swdata_q[b*8 +: 8] <= dma_rdata_i[b*8 +: 8];
    end
  end

  // H-PT1 Domain 4a: Isolated byte-sliced counter & length flops (`st_off_q` 64b,
  // `off_q` 32b, `total_q` 32b, `wlen_q` 32b — removes 160-bit guard broadcast from `p_fsm`!)
  wire chk_data_start = !reset_pending_i && (state_q == SCheck) && (is_tin || is_tout) && !io_chk_bad && !dtot_z;
  wire chk_id_start   = !reset_pending_i && (state_q == SCheck) && !(is_tin || is_tout) && is_tgetid && id_ok;
  wire step_in_more   = !reset_pending_i && (state_q == SInWr)  && drsp && !dma_err_i && more_beats_w;
  wire step_out_more  = !reset_pending_i && (state_q == SOutWr) && srsp && !st_err_i  && more_beats_w;
  wire step_any_more  = step_in_more || step_out_more;
  wire in_done_ok     = !reset_pending_i && (state_q == SInWr)  && drsp && !dma_err_i && !more_beats_w;
  wire id_done_ok     = !reset_pending_i && (state_q == SId)    && drsp && !dma_err_i && !off_is0 && !off_is8;
  wire st_err_wlen1   = !reset_pending_i && (state_q == SStatus) && port_quiet && (status_q != StOk);
  wire [63:0] sec_byte_init = {sector_q[54:0], 9'h0};
  wire [31:0] dtot_p1_w     = data_total[31:0] + 32'd1;

  for (genvar b = 0; b < 8; b++) begin : gen_stoff_b
    logic ci_b, sm_b;
    assign ci_b = chk_data_start;
    assign sm_b = step_any_more;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_st_b
      if (!rst_ni)   st_off_q[b*8 +: 8] <= '0;
      else if (ci_b) st_off_q[b*8 +: 8] <= sec_byte_init[b*8 +: 8];
      else if (sm_b) st_off_q[b*8 +: 8] <= st_off_p8_w[b*8 +: 8];
    end
  end

  wire off_clr_ev = chk_data_start || chk_id_start || (step_any_more && !seg_has_more_w);
  wire off_inc_ev = step_any_more && seg_has_more_w;
  wire off_id_8   = !reset_pending_i && (state_q == SId) && drsp && !dma_err_i && off_is0;
  wire off_id_16  = !reset_pending_i && (state_q == SId) && drsp && !dma_err_i && !off_is0 && off_is8;
  for (genvar b = 0; b < 4; b++) begin : gen_cnt32_b
    logic oc_b, oi_b, cd_b, w1_b, wt_b, wi_b;
    assign oc_b = off_clr_ev;
    assign oi_b = off_inc_ev;
    assign cd_b = chk_data_start;
    assign w1_b = (!reset_pending_i && (state_q == SCheck)) || st_err_wlen1;
    assign wt_b = in_done_ok;
    assign wi_b = id_done_ok;
    wire [7:0] id_off_b = (b == 0) ? (off_id_8 ? 8'd8 : 8'd16) : 8'd0;
    wire [7:0] w1_val_b = (b == 0) ? 8'd1  : 8'd0;
    wire [7:0] wi_val_b = (b == 0) ? 8'd21 : 8'd0;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_off_b
      if (!rst_ni)                 off_q[b*8 +: 8] <= '0;
      else if (oc_b)               off_q[b*8 +: 8] <= '0;
      else if (oi_b)               off_q[b*8 +: 8] <= off_p8_w[b*8 +: 8];
      else if (off_id_8 || off_id_16) off_q[b*8 +: 8] <= id_off_b;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_tot_b
      if (!rst_ni)   total_q[b*8 +: 8] <= '0;
      else if (cd_b) total_q[b*8 +: 8] <= dtot_p1_w[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_wln_b
      if (!rst_ni)   wlen_q[b*8 +: 8] <= '0;
      else if (w1_b) wlen_q[b*8 +: 8] <= w1_val_b;
      else if (wt_b) wlen_q[b*8 +: 8] <= total_q[b*8 +: 8];
      else if (wi_b) wlen_q[b*8 +: 8] <= wi_val_b;
    end
  end

  // H-PT1 Domain 4b: Narrow control FSM (<20 bits total!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q <= SIdle; seg_q <= '0;
      hbeat_q <= '0; hbeats_q <= '0; status_q <= '0;
      dpend_q <= 1'b0; dout_q <= 1'b0; dwe_q <= 1'b0; dbe_q <= '0;
      spend_q <= 1'b0; sout_q <= 1'b0; swe_q <= 1'b0;
      rsp_q <= 1'b0; rsp_fault_q <= 1'b0; flush_q <= 1'b0;
    end else begin
      if (flush_q && (st_flush_ack_i || st_flush_err_i)) flush_q <= 1'b0;
      rsp_q       <= 1'b0;
      rsp_fault_q <= 1'b0;
      if (dpend_q && dma_gnt_i) begin dpend_q <= 1'b0; dout_q <= 1'b1; end
      if (drsp) dout_q <= 1'b0;
      if (spend_q && st_gnt_i) begin spend_q <= 1'b0; sout_q <= 1'b1; end
      if (srsp) sout_q <= 1'b0;

      if (reset_pending_i) begin
        if (!(dpend_q && dma_gnt_i)) dpend_q <= 1'b0;
        if (!(spend_q && st_gnt_i))  spend_q <= 1'b0;
        state_q <= SIdle;
      end else begin
        unique case (state_q)
          SIdle: if (req_valid_i && req_ready_o) begin
            if (sidle_bad) state_q <= SFault;
            else begin
              hbeat_q  <= '0;
              hbeats_q <= (req_seg_addr_i[0][2:0] == 3'd0) ? 2'd2 : 2'd3;
              dpend_q  <= 1'b1; dwe_q <= 1'b0; dbe_q <= '0;
              state_q  <= SHdr;
            end
          end
          SHdr: if (drsp) begin
            if (dma_err_i) state_q <= SFault;
            else if ((hbeat_q + 2'd1) == hbeats_q) state_q <= SParse;
            else begin
              hbeat_q <= hbeat_q + 2'd1;
              dpend_q <= 1'b1;
            end
          end
          SParse: state_q <= SCheck;
          SCheck: begin
            state_q <= SStatus;
            if (is_tin || is_tout) begin
              if (io_chk_bad) status_q <= StIoErr;
              else if (dtot_z) status_q <= StOk;
              else begin
                seg_q <= SegW'(1);
                if (is_tin) begin
                  spend_q <= 1'b1; swe_q <= 1'b0; state_q <= SInRd;
                end else begin
                  dpend_q <= 1'b1; dwe_q <= 1'b0; dbe_q <= '0; state_q <= SOutRd;
                end
              end
            end else if (is_tgetid) begin
              if (!id_ok) status_q <= StIoErr;
              else begin
                dpend_q <= 1'b1; dwe_q <= 1'b1; dbe_q <= 8'hFF;
                state_q <= SId;
              end
            end else if (is_tflush && flush_en_i) begin
              flush_q <= 1'b1; state_q <= SFlush;
            end else status_q <= StUnsupp;
          end
          SInRd: if (srsp) begin
            if (st_err_i) begin status_q <= StIoErr; state_q <= SStatus; end
            else begin
              dpend_q <= 1'b1; dwe_q <= 1'b1; dbe_q <= 8'hFF; state_q <= SInWr;
            end
          end
          SInWr: if (drsp) begin
            if (dma_err_i) state_q <= SFault;
            else if (more_beats_w) begin
              if (!seg_has_more_w) seg_q <= seg_p1_w;
              spend_q <= 1'b1; swe_q <= 1'b0; state_q <= SInRd;
            end else begin
              status_q <= StOk; state_q <= SStatus;
            end
          end
          SOutRd: if (drsp) begin
            if (dma_err_i) state_q <= SFault;
            else begin spend_q <= 1'b1; swe_q <= 1'b1; state_q <= SOutWr; end
          end
          SOutWr: if (srsp) begin
            if (st_err_i) begin status_q <= StIoErr; state_q <= SStatus; end
            else if (more_beats_w) begin
              if (!seg_has_more_w) seg_q <= seg_p1_w;
              dpend_q <= 1'b1; dwe_q <= 1'b0; dbe_q <= '0; state_q <= SOutRd;
            end else begin
              status_q <= StOk; state_q <= SStatus;
            end
          end
          SId: if (drsp) begin
            if (dma_err_i) state_q <= SFault;
            else if (off_is0) dpend_q <= 1'b1;
            else if (off_is8) begin dpend_q <= 1'b1; dbe_q <= 8'h0F; end
            else begin status_q <= StOk; state_q <= SStatus; end
          end
          SStatus: if (port_quiet) begin
            dpend_q <= 1'b1; dwe_q <= 1'b1; dbe_q <= st_dbe_w;
            state_q <= SRsp;
          end
          SRsp: if (drsp) begin
            if (dma_err_i) state_q <= SFault;
            else begin rsp_q <= 1'b1; state_q <= SIdle; end
          end
          SFlush: if (flush_q && (st_flush_ack_i || st_flush_err_i)) begin
            status_q <= st_flush_err_i ? StIoErr : StOk;
            state_q  <= SStatus;
          end
          SFault: if (port_quiet) begin
            rsp_q <= 1'b1; rsp_fault_q <= 1'b1; state_q <= SIdle;
          end
          default: state_q <= SIdle;
        endcase
      end
    end
  end
endmodule
