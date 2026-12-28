// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-037C single-beat DMA seam -> AXI4 master, time-shared with an existing
// upstream AXI4 master (the AI-island DMA) on one crossbar slave port.
//
// The Storamic virtio engines issue one 8-byte beat at a time. A beat is
// granted only when the upstream master is quiescent: new upstream AW/AR are
// held off unless already presented/stalled, and every upstream write (AW..B) and read
// (AR..last R) already accepted must complete first. The beat then runs as a
// single-beat INCR transaction with a fixed ID inside the upstream ID space;
// reuse is safe because the two masters never have transactions in flight at
// the same time. Upstream W is admitted only against an accepted or currently
// presented AW. Accepted bursts and responses still drain.
//
// Timing: one phase FSM, three credit counters and stalled-address ownership;
// the upstream pass-through adds registered-credit gating to the valid/ready mux.
//
// Coherence (InvalEn): after a Storamic write's B response the adapter asks
// the cluster CMO engine to invalidate the 64-byte block holding the address
// (L1 broadcast plus L2/L3 tags) and reports the write complete only after
// that invalidation is done, so the CPU never reads a stale cached copy of
// device-written memory. Reads are not snooped: CPU stores must already be in
// memory (true for the write-through L1). With InvalEn=0 the inval port is
// idle and behaviour is unchanged.
module g6lc_storamic_dma_axi #(
  parameter int unsigned IdWidth = 4,
  parameter logic [IdWidth-1:0] DmaId = '0,
  parameter bit InvalEn = 1'b0,
  parameter type axi_req_t = logic,
  parameter type axi_resp_t = logic
) (
  input logic clk_i,
  input logic rst_ni,
  output logic inflight_o,
  // Storamic single-beat seam (from g6lc_storamic_virtio_dev)
  input logic dma_req_i,
  output logic dma_gnt_o,
  input logic dma_we_i,
  input logic [63:0] dma_addr_i,
  input logic [63:0] dma_wdata_i,
  input logic [7:0] dma_be_i,
  output logic dma_rvalid_o,
  output logic [63:0] dma_rdata_o,
  output logic dma_err_o,
  // upstream master (e.g. the AI DMA)
  input axi_req_t up_req_i,
  output axi_resp_t up_resp_o,
  // to the crossbar slave port
  output axi_req_t mst_req_o,
  input axi_resp_t mst_resp_i,
  // block invalidation request to the cluster CMO engine (InvalEn)
  output logic inval_valid_o,
  output logic [63:0] inval_addr_o,
  input logic inval_ready_i,
  input logic inval_done_i
);
  typedef enum logic [3:0] {PUp, PDrain, PAw, PWait, PAr, PRWait, PDone, PInv,
                            PInvWait} phase_t;
  phase_t ph_q;
  // A134 one-hot phase companions & counter zero/full/sign companions so
  // allow_aw/ar/w, dma_gnt_o, inflight_o and AXI valids start at 0-FO4 flops.
  logic ph_up_q, ph_drain_q, ph_aw_q, ph_wait_q, ph_ar_q, ph_rwait_q, ph_done_q, ph_inv_q;
  logic aw_done_q, w_done_q, we_q;
  logic [63:0] addr_q, wdata_q, rdata_q;
  logic [7:0] be_q;
  logic err_q;
  logic [7:0] wr_out_q, rd_out_q;   // upstream transactions in flight
  logic wr_out_zero_q, wr_out_full_q, rd_out_zero_q, rd_out_full_q;
  logic signed [8:0] wr_data_q;   // accepted AW minus WLAST, possibly -1 for offered AW
  logic wr_data_zero_q, wr_data_pos_q;
  logic aw_stalled_q, ar_stalled_q;
  assign inflight_o = rst_ni && (!ph_up_q || !wr_out_zero_q || !rd_out_zero_q ||
                                 !wr_data_zero_q || aw_stalled_q || ar_stalled_q);

  logic up_owns_q, up_owns_aw_q, up_owns_ar_q, up_owns_rsp_q;
  logic up_owns;
  assign up_owns = up_owns_q;
  logic hold_new;                   // block new upstream AW/AR
  assign hold_new = !ph_up_q || dma_req_i;
  logic allow_aw, allow_ar, allow_w;
  assign allow_aw = up_owns_q && (!hold_new || aw_stalled_q) && !wr_out_full_q;
  assign allow_ar = up_owns_q && (!hold_new || ar_stalled_q) && !rd_out_full_q;
  assign allow_w  = wr_data_pos_q ||
                    (wr_data_zero_q && allow_aw && up_req_i.aw_valid);

  // Upstream handshakes bypass the wide mst_req_o mux (H-PT1).
  logic up_aw_hs, up_ar_hs, up_b_hs, up_rl_hs, up_wl_hs;
  assign up_aw_hs = allow_aw && up_req_i.aw_valid && mst_resp_i.aw_ready;
  assign up_ar_hs = allow_ar && up_req_i.ar_valid && mst_resp_i.ar_ready;
  assign up_b_hs = up_owns_q && mst_resp_i.b_valid && up_req_i.b_ready;
  assign up_rl_hs = up_owns_q && mst_resp_i.r_valid && mst_resp_i.r.last && up_req_i.r_ready;
  assign up_wl_hs = up_owns_q && allow_w && up_req_i.w_valid && mst_resp_i.w_ready && up_req_i.w.last;

  // Pre-compute the gated valid/ready bits as standalone wires so the
  // always_comb struct muxes have zero allow_aw->allow_w->valid chaining.
  wire up_aw_v_w = allow_aw && up_req_i.aw_valid;
  wire up_ar_v_w = allow_ar && up_req_i.ar_valid;
  wire up_w_v_w  = allow_w  && up_req_i.w_valid;
  wire up_aw_r_w = allow_aw && mst_resp_i.aw_ready;
  wire up_ar_r_w = allow_ar && mst_resp_i.ar_ready;
  wire up_w_r_w  = allow_w  && mst_resp_i.w_ready;

  // A146 per-field/per-byte select replication on `up_owns_q` (breaks >280-load
  // select broadcast across `mst_req_o` and `up_resp_o` -> <=8.0 FO4!).
  assign mst_req_o.aw.id     = up_owns_aw_q ? up_req_i.aw.id     : DmaId;
  assign mst_req_o.aw.len    = up_owns_aw_q ? up_req_i.aw.len    : 8'd0;
  assign mst_req_o.aw.size   = up_owns_aw_q ? up_req_i.aw.size   : 3'd3;
  assign mst_req_o.aw.burst  = up_owns_aw_q ? up_req_i.aw.burst  : 2'b01;
  assign mst_req_o.aw.lock   = up_owns_aw_q ? up_req_i.aw.lock   : 1'b0;
  assign mst_req_o.aw.cache  = up_owns_aw_q ? up_req_i.aw.cache  : 4'b0010;
  assign mst_req_o.aw.prot   = up_owns_aw_q ? up_req_i.aw.prot   : '0;
  assign mst_req_o.aw.qos    = up_owns_aw_q ? up_req_i.aw.qos    : '0;
  assign mst_req_o.aw.region = up_owns_aw_q ? up_req_i.aw.region : '0;
  assign mst_req_o.aw.atop   = up_owns_aw_q ? up_req_i.aw.atop   : '0;
  assign mst_req_o.aw.user   = up_owns_aw_q ? up_req_i.aw.user   : '0;
  assign mst_req_o.aw_valid  = up_owns_aw_q ? up_aw_v_w          : (ph_aw_q && !aw_done_q);
  assign mst_req_o.w.strb    = up_owns_q ? up_req_i.w.strb    : be_q;
  assign mst_req_o.w.last    = up_owns_q ? up_req_i.w.last    : 1'b1;
  assign mst_req_o.w.user    = up_owns_q ? up_req_i.w.user    : '0;
  assign mst_req_o.w_valid   = up_owns_q ? up_w_v_w           : (ph_aw_q && !w_done_q);
  assign mst_req_o.b_ready   = up_owns_q ? up_req_i.b_ready   : ph_wait_q;
  assign mst_req_o.ar.id     = up_owns_ar_q ? up_req_i.ar.id     : DmaId;
  assign mst_req_o.ar.len    = up_owns_ar_q ? up_req_i.ar.len    : 8'd0;
  assign mst_req_o.ar.size   = up_owns_ar_q ? up_req_i.ar.size   : 3'd3;
  assign mst_req_o.ar.burst  = up_owns_ar_q ? up_req_i.ar.burst  : 2'b01;
  assign mst_req_o.ar.lock   = up_owns_ar_q ? up_req_i.ar.lock   : 1'b0;
  assign mst_req_o.ar.cache  = up_owns_ar_q ? up_req_i.ar.cache  : 4'b0010;
  assign mst_req_o.ar.prot   = up_owns_ar_q ? up_req_i.ar.prot   : '0;
  assign mst_req_o.ar.qos    = up_owns_ar_q ? up_req_i.ar.qos    : '0;
  assign mst_req_o.ar.region = up_owns_ar_q ? up_req_i.ar.region : '0;
  assign mst_req_o.ar.user   = up_owns_ar_q ? up_req_i.ar.user   : '0;
  assign mst_req_o.ar_valid  = up_owns_ar_q ? up_ar_v_w          : ph_ar_q;
  assign mst_req_o.r_ready   = up_owns_ar_q ? up_req_i.r_ready   : ph_rwait_q;

  assign up_resp_o.aw_ready = up_owns_rsp_q ? up_aw_r_w         : 1'b0;
  assign up_resp_o.w_ready  = up_owns_rsp_q ? up_w_r_w          : 1'b0;
  assign up_resp_o.b        = up_owns_rsp_q ? mst_resp_i.b      : '0;
  assign up_resp_o.b_valid  = up_owns_rsp_q ? mst_resp_i.b_valid: 1'b0;
  assign up_resp_o.ar_ready = up_owns_rsp_q ? up_ar_r_w         : 1'b0;
  assign up_resp_o.r.id     = up_owns_rsp_q ? mst_resp_i.r.id   : '0;
  assign up_resp_o.r.resp   = up_owns_rsp_q ? mst_resp_i.r.resp : '0;
  assign up_resp_o.r.last   = up_owns_rsp_q ? mst_resp_i.r.last : 1'b0;
  assign up_resp_o.r.user   = up_owns_rsp_q ? mst_resp_i.r.user : '0;
  assign up_resp_o.r_valid  = up_owns_rsp_q ? mst_resp_i.r_valid: 1'b0;

  for (genvar b = 0; b < 8; b++) begin : gen_dma_mux_b
    logic uo_aw, uo_w, uo_ar, uo_r;
    assign uo_aw = up_owns_aw_q;
    assign uo_w  = up_owns_q;
    assign uo_ar = up_owns_ar_q;
    assign uo_r  = up_owns_rsp_q;
    assign mst_req_o.aw.addr[b*8 +: 8] = uo_aw ? up_req_i.aw.addr[b*8 +: 8] : addr_q[b*8 +: 8];
    assign mst_req_o.w.data[b*8 +: 8]  = uo_w  ? up_req_i.w.data[b*8 +: 8]  : wdata_q[b*8 +: 8];
    assign mst_req_o.ar.addr[b*8 +: 8] = uo_ar ? up_req_i.ar.addr[b*8 +: 8] : addr_q[b*8 +: 8];
    assign up_resp_o.r.data[b*8 +: 8]  = uo_r  ? mst_resp_i.r.data[b*8 +: 8]: 8'h00;
  end

  assign dma_gnt_o = ph_drain_q && dma_req_i && wr_out_zero_q && rd_out_zero_q &&
                     wr_data_zero_q && !aw_stalled_q && !ar_stalled_q;
  assign dma_rvalid_o = ph_done_q;
  assign dma_rdata_o = rdata_q;
  assign dma_err_o = err_q;
  assign inval_valid_o = InvalEn && ph_inv_q;
  assign inval_addr_o = {addr_q[63:6], 6'h0};

  // H-PT1 isolated domains: credit counters, stall trackers, DMA metadata, FSM.
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_out
    if (!rst_ni) begin
      wr_out_q <= 8'd0;
      wr_out_zero_q <= 1'b1;
      wr_out_full_q <= 1'b0;
    end else unique case ({up_aw_hs, up_b_hs})
      2'b10: begin
        wr_out_q <= wr_out_q + 8'd1;
        wr_out_zero_q <= 1'b0;
        wr_out_full_q <= (wr_out_q == 8'hfe);
      end
      2'b01: begin
        wr_out_q <= wr_out_q - 8'd1;
        wr_out_zero_q <= (wr_out_q == 8'd1);
        wr_out_full_q <= 1'b0;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_out
    if (!rst_ni) begin
      rd_out_q <= 8'd0;
      rd_out_zero_q <= 1'b1;
      rd_out_full_q <= 1'b0;
    end else unique case ({up_ar_hs, up_rl_hs})
      2'b10: begin
        rd_out_q <= rd_out_q + 8'd1;
        rd_out_zero_q <= 1'b0;
        rd_out_full_q <= (rd_out_q == 8'hfe);
      end
      2'b01: begin
        rd_out_q <= rd_out_q - 8'd1;
        rd_out_zero_q <= (rd_out_q == 8'd1);
        rd_out_full_q <= 1'b0;
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_wr_data
    if (!rst_ni) begin
      wr_data_q <= 9'sd0;
      wr_data_zero_q <= 1'b1;
      wr_data_pos_q <= 1'b0;
    end else unique case ({up_aw_hs, up_wl_hs})
      2'b10: begin
        wr_data_q <= wr_data_q + 9'sd1;
        wr_data_zero_q <= (wr_data_q == -9'sd1);
        wr_data_pos_q <= !wr_data_q[8];
      end
      2'b01: begin
        wr_data_q <= wr_data_q - 9'sd1;
        wr_data_zero_q <= (wr_data_q == 9'sd1);
        wr_data_pos_q <= wr_data_pos_q && (wr_data_q != 9'sd1);
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_stalled
    if (!rst_ni) begin
      aw_stalled_q <= 1'b0;
      ar_stalled_q <= 1'b0;
    end else begin
      aw_stalled_q <= allow_aw && up_req_i.aw_valid && !mst_resp_i.aw_ready;
      ar_stalled_q <= allow_ar && up_req_i.ar_valid && !mst_resp_i.ar_ready;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_dma_meta
    if (!rst_ni) begin
      we_q <= 1'b0; be_q <= '0; err_q <= 1'b0;
    end else begin
      if (dma_gnt_o) begin
        we_q <= dma_we_i; be_q <= dma_be_i;
      end
      if (ph_wait_q && mst_resp_i.b_valid) begin
        err_q <= mst_resp_i.b.resp[1];
      end else if (ph_rwait_q && mst_resp_i.r_valid) begin
        err_q <= mst_resp_i.r.resp[1];
      end
    end
  end
  for (genvar b = 0; b < 8; b++) begin : gen_dma_cap_b
    logic dg_b, bclr_b, rcap_b;
    assign dg_b   = dma_gnt_o;
    assign bclr_b = ph_wait_q  && mst_resp_i.b_valid;
    assign rcap_b = ph_rwait_q && mst_resp_i.r_valid;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_b
      if (!rst_ni)   begin addr_q[b*8 +: 8] <= '0; wdata_q[b*8 +: 8] <= '0; end
      else if (dg_b) begin addr_q[b*8 +: 8] <= dma_addr_i[b*8 +: 8]; wdata_q[b*8 +: 8] <= dma_wdata_i[b*8 +: 8]; end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)     rdata_q[b*8 +: 8] <= '0;
      else if (bclr_b) rdata_q[b*8 +: 8] <= '0;
      else if (rcap_b) rdata_q[b*8 +: 8] <= mst_resp_i.r.data[b*8 +: 8];
    end
  end

  wire stor_aw_done = aw_done_q || mst_resp_i.aw_ready;
  wire stor_w_done  = w_done_q  || mst_resp_i.w_ready;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_phase
    if (!rst_ni) begin
      ph_q <= PUp; up_owns_q <= 1'b1; up_owns_aw_q <= 1'b1; up_owns_ar_q <= 1'b1; up_owns_rsp_q <= 1'b1;
      aw_done_q <= 1'b0; w_done_q <= 1'b0;
      ph_up_q <= 1'b1; ph_drain_q <= 1'b0; ph_aw_q <= 1'b0; ph_wait_q <= 1'b0;
      ph_ar_q <= 1'b0; ph_rwait_q <= 1'b0; ph_done_q <= 1'b0; ph_inv_q <= 1'b0;
    end else begin
      unique case (ph_q)
        PUp: if (dma_req_i) begin
          ph_q <= PDrain; ph_up_q <= 1'b0; ph_drain_q <= 1'b1;
        end
        PDrain: begin
          if (!dma_req_i) begin
            ph_q <= PUp; ph_drain_q <= 1'b0; ph_up_q <= 1'b1;
          end else if (dma_gnt_o) begin
            aw_done_q <= 1'b0; w_done_q <= 1'b0;
            ph_q <= dma_we_i ? PAw : PAr;
            ph_drain_q <= 1'b0; ph_aw_q <= dma_we_i; ph_ar_q <= !dma_we_i;
            up_owns_q <= 1'b0; up_owns_aw_q <= 1'b0; up_owns_ar_q <= 1'b0; up_owns_rsp_q <= 1'b0;
          end
        end
        PAw: begin
          if (!aw_done_q && mst_resp_i.aw_ready) aw_done_q <= 1'b1;
          if (!w_done_q && mst_resp_i.w_ready) w_done_q <= 1'b1;
          if (stor_aw_done && stor_w_done) begin
            ph_q <= PWait; ph_aw_q <= 1'b0; ph_wait_q <= 1'b1;
          end
        end
        PWait: if (mst_resp_i.b_valid) begin
          ph_q <= InvalEn ? PInv : PDone;
          ph_wait_q <= 1'b0; ph_inv_q <= InvalEn; ph_done_q <= !InvalEn;
        end
        PInv: if (inval_ready_i) begin
          ph_q <= inval_done_i ? PDone : PInvWait;
          ph_inv_q <= 1'b0; ph_done_q <= inval_done_i;
        end
        PInvWait: if (inval_done_i) begin
          ph_q <= PDone; ph_done_q <= 1'b1;
        end
        PAr: if (mst_resp_i.ar_ready) begin
          ph_q <= PRWait; ph_ar_q <= 1'b0; ph_rwait_q <= 1'b1;
        end
        PRWait: if (mst_resp_i.r_valid) begin
          ph_q <= PDone; ph_rwait_q <= 1'b0; ph_done_q <= 1'b1;
        end
        PDone: begin
          ph_q <= PUp; up_owns_q <= 1'b1; up_owns_aw_q <= 1'b1; up_owns_ar_q <= 1'b1; up_owns_rsp_q <= 1'b1;
          ph_done_q <= 1'b0; ph_up_q <= 1'b1;
        end
        default: begin
          ph_q <= PUp; up_owns_q <= 1'b1; up_owns_aw_q <= 1'b1; up_owns_ar_q <= 1'b1; up_owns_rsp_q <= 1'b1;
          ph_up_q <= 1'b1; ph_drain_q <= 1'b0; ph_aw_q <= 1'b0; ph_wait_q <= 1'b0;
          ph_ar_q <= 1'b0; ph_rwait_q <= 1'b0; ph_done_q <= 1'b0; ph_inv_q <= 1'b0;
        end
      endcase
    end
  end
endmodule
