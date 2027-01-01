// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-034 standalone VirtIO 1.4 MMIO register/state block (one device, one
// queue, ST-033A profile). AXI-Lite ctrl seam identical in shape to
// g6lc_storamic_regs: AW and W latch independently, one read and one write
// outstanding, held B/R responses, async active-low reset. The transport
// exposes VERSION_1 only, one 128-deep queue, a 96-byte block config window
// (capacity snapshot + ConfigGeneration), a Level IRQ from InterruptStatus,
// and a Status=0/reset that waits for dma_idle_i before clearing. QueueReady
// runs the alignment/extent legality checks; QueueNotify pulses notify_o
// only for a fully-armed queue under DRIVER_OK. DEVICE_NEEDS_RESET is
// device-set only and blocks notify.
module g6lc_storamic_virtio_mmio #(
  parameter logic [31:0] VendorId = 32'h0,
  parameter int unsigned QueueNumMax = 128
) (
  input logic clk_i,
  input logic rst_ni,
  input logic quiesce_i,
  output logic inflight_o,
  input g6lc_storamic_pkg::axil_req_t ctrl_req_i,
  output g6lc_storamic_pkg::axil_resp_t ctrl_resp_o,
  input logic device_usable_i,
  input logic [63:0] capacity_i,
  input logic capacity_update_i,
  // ST-037D: the store reports durable completion, so VIRTIO_BLK_F_FLUSH
  // (feature bit 9) may be offered. 0 for the volatile model store.
  input logic flush_cap_i,
  input logic dma_idle_i,
  input logic used_event_i,
  input logic ring_fault_i,
  output logic notify_o,
  output logic irq_o,
  output logic driver_ok_o,
  output logic features_ok_o,
  output logic [63:0] driver_features_o,
  output logic [7:0] reset_epoch_o,
  output logic queue_ready_o,
  output logic [15:0] queue_num_o,
  output logic [63:0] queue_desc_o,
  output logic [63:0] queue_driver_o,
  output logic [63:0] queue_device_o,
  output logic reset_pending_o
);

  if (!(QueueNumMax >= 1 && QueueNumMax <= 128 &&
        (QueueNumMax & (QueueNumMax - 1)) == 0)) begin : gen_qmax_guard
    // pragma translate_off
    initial $fatal(1, "STORAMIC_VIRTIO_QUEUEMAX");
    // pragma translate_on
  end

  // ---- AXI-Lite channel state (AW and W latch independently) ----
  logic [11:0] aw_addr_q;
  logic aw_v_q, w_v_q, b_v_q, r_v_q;
  logic [31:0] w_data_q;
  logic [3:0] w_strb_q;
  logic [1:0] b_resp_q, r_resp_q;
  logic [31:0] r_data_q;
  logic [11:0] ar_addr_q;

  // ---- architectural state ----
  logic [7:0] status_q;        // {FAILED[7], NEEDS_RESET[6], FOK[3], DOK[2]}
  logic reset_pend_q;
  logic [31:0] drv_feat0_q, drv_feat1_q;
  logic [31:0] feat_sel_q, drv_sel_q, qsel_q;
  // A134 companion flags for selector/status equality so read decode and write
  // gates start directly from 0-FO4 flops instead of 32-bit comparators.
  logic feat_sel_is0_q, feat_sel_is1_q, drv_sel_is0_q, drv_sel_is1_q, qsel_is0_q;
  logic status_is0_q;
  logic [15:0] qnum_q;
  logic qnum_ok_q;
  logic [63:0] qdesc_q, qdrv_q, qdev_q;
  logic qready_q;
  logic [1:0] irqst_q;
  logic [7:0] epoch_q, cfggen_q;
  logic [63:0] cap_q;

  localparam logic [7:0] StatusWritable = 8'h8F; // {128,8,4,2,1}

  logic notify_q;
  // A ring fault registered on the same edge as an accepted QueueNotify
  // suppresses the pulse: DEVICE_NEEDS_RESET always blocks new work.
  assign notify_o = notify_q && !status_q[6];
  assign driver_ok_o = status_q[2];
  assign features_ok_o = status_q[3];
  assign driver_features_o = {drv_feat1_q, drv_feat0_q};
  assign reset_epoch_o = epoch_q;
  assign queue_ready_o = qready_q;
  assign queue_num_o = qnum_q;
  assign queue_desc_o = qdesc_q;
  assign queue_driver_o = qdrv_q;
  assign queue_device_o = qdev_q;
  assign reset_pending_o = reset_pend_q;
  assign irq_o = |irqst_q;

  // Constant LUT for legal power-of-2 queue sizes (eliminates 16-bit subtractor).
  function automatic bit pow2_qnum16(input logic [15:0] v);
    if (v > 16'(QueueNumMax)) return 1'b0;
    unique case (v)
      16'd1, 16'd2, 16'd4, 16'd8, 16'd16, 16'd32, 16'd64, 16'd128: return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

  // ---- read decode (bit-slice window checks, zero 12-bit/32-bit comparators) ----
  wire [11:0] ar_a = ctrl_req_i.ar.addr[11:0];
  wire ar_in_regs  = (ar_a[11:8] == 4'h0);
  // 0x100..0x15f <=> ar_a[11:8]==4'h1 && ar_a[7:5] in {0,1,2}
  wire ar_in_cfg   = (ar_a[11:8] == 4'h1) && !ar_a[7] && !(ar_a[6] && ar_a[5]);
  wire [31:0] feat_rd_w = feat_sel_is1_q ? 32'h1 :
                          feat_sel_is0_q ? {22'h0, flush_cap_i, 9'h0} : 32'h0;
  wire [31:0] cfg_rd_w  = (ar_a[7:2] == 6'h00) ? cap_q[31:0] :
                          (ar_a[7:2] == 6'h01) ? cap_q[63:32] : 32'h0;

  logic [31:0] reg_rd_data;
  logic reg_rd_err;
  always_comb begin : p_rd_regs
    reg_rd_data = 32'h0;
    reg_rd_err  = 1'b0;
    case (ar_a[7:0])
      8'h00: reg_rd_data = 32'h7472_6976;
      8'h04: reg_rd_data = 32'd2;
      8'h08: reg_rd_data = {30'h0, device_usable_i, 1'b0};
      8'h0C: reg_rd_data = VendorId;
      8'h10: reg_rd_data = feat_rd_w;
      8'h34: reg_rd_data = qsel_is0_q ? 32'(QueueNumMax) : 32'h0;
      8'h44: reg_rd_data = {31'h0, qsel_is0_q && qready_q};
      8'h60: reg_rd_data = {30'h0, irqst_q};
      8'h70: reg_rd_data = {24'h0, status_q};
      8'hB0, 8'hB4: reg_rd_data = 32'hFFFF_FFFF;
      8'hB8, 8'hBC: reg_rd_data = 32'h0;
      8'hC0: reg_rd_data = 32'h0;
      8'hFC: reg_rd_data = {24'h0, cfggen_q};
      default: reg_rd_err = 1'b1;
    endcase
  end

  logic [31:0] rd_data;
  logic rd_err;
  assign rd_err  = ar_in_regs ? ((ar_a[1:0] != 2'b00) || reg_rd_err) : !ar_in_cfg;
  assign rd_data = ar_in_regs ? reg_rd_data : (ar_in_cfg ? cfg_rd_w : 32'h0);

  // ---- write decode (A146 per-byte replicated `w_v_q` select so `wr_data`
  // never pays >12-consumer shared select-broadcast load!) ----
  logic [31:0] wr_data, wr_data_sel, wr_data_qcfg;
  logic [3:0]  wr_strb;
  logic        wr_err;
  for (genvar b = 0; b < 4; b++) begin : gen_wdata_b
    logic wv_a, wv_b, wv_c;
    assign wv_a = w_v_q;
    assign wv_b = w_v_q;
    assign wv_c = w_v_q;
    assign wr_data[b*8 +: 8]      = wv_a ? w_data_q[b*8 +: 8] : ctrl_req_i.w.data[b*8 +: 8];
    assign wr_data_sel[b*8 +: 8]  = wv_b ? w_data_q[b*8 +: 8] : ctrl_req_i.w.data[b*8 +: 8];
    assign wr_data_qcfg[b*8 +: 8] = wv_c ? w_data_q[b*8 +: 8] : ctrl_req_i.w.data[b*8 +: 8];
  end
  assign wr_strb = w_v_q ? w_strb_q : ctrl_req_i.w.strb;

  wire aw_rdy_w = !aw_v_q && !b_v_q && (!quiesce_i || w_v_q);
  wire w_rdy_w  = !w_v_q  && !b_v_q && (!quiesce_i || aw_v_q);
  wire ar_rdy_w = !r_v_q  && !quiesce_i;
  wire aw_hs    = ctrl_req_i.aw_valid && aw_rdy_w;
  wire w_hs     = ctrl_req_i.w_valid  && w_rdy_w;
  wire ar_hs    = ctrl_req_i.ar_valid && ar_rdy_w;
  wire b_hs     = b_v_q && ctrl_req_i.b_ready;
  wire r_hs     = r_v_q && ctrl_req_i.r_ready;

  logic wr_go;
  assign wr_go = (aw_v_q || aw_hs) && (w_v_q || w_hs);
  logic [11:0] aw_a;
  assign aw_a = aw_v_q ? aw_addr_q : ctrl_req_i.aw.addr[11:0];

  wire aw_in_regs = (aw_a[11:8] == 4'h0);
  wire aw_in_cfg  = (aw_a[11:8] == 4'h1) && !aw_a[7] && !(aw_a[6] && aw_a[5]);
  logic aw_reg_ok;
  always_comb begin : p_wr_ok
    case (aw_a[7:0])
      8'h14, 8'h20, 8'h24, 8'h30, 8'h38, 8'h44, 8'h50,
      8'h64, 8'h70, 8'h80, 8'h84, 8'h90, 8'h94, 8'hA0,
      8'hA4, 8'hAC, 8'hC0: aw_reg_ok = 1'b1;
      default: aw_reg_ok = 1'b0;
    endcase
  end
  assign wr_err = aw_in_regs ? ((aw_a[1:0] != 2'b00) || (wr_strb != 4'hF) || !aw_reg_ok) :
                  !aw_in_cfg;

  wire wr_exec   = wr_go && !b_v_q;
  wire wr_reg_en = wr_exec && !wr_err && !reset_pend_q && aw_in_regs;
  wire rst_done  = reset_pend_q && dma_idle_i;
  wire wr_data_z = (wr_data[15:0] == 16'h0) && (wr_data[31:16] == 16'h0);

  // H-RL3 narrow 21-bit low-sum + 44-bit carry-increment overflow check!
  // Since qnum_q <= 128, (qnum_q << 4) <= 2048, (qnum_q << 1) + 6 <= 262,
  // (qnum_q << 3) + 6 <= 1030 — every ring span fits in 12 bits!
  // For 64-bit `base` and 12-bit `span > 0`, `base + span > 2^64` iff
  // `base[63:16] == 48'hFFFF_FFFF_FFFF` AND `{1'b0, base[15:0]} + span > 17'h1_0000`
  // — ZERO 65-bit adders, 100% bit-exact for all 64-bit addresses!
  logic [7:0] nstatus;
  logic fok_ok, dok_ok, qnum_ok, align_ok, extent_ok;
  assign nstatus = wr_data[7:0] & StatusWritable;
  wire fok_lo_ok = (((drv_feat0_q[15:0] & (flush_cap_i ? ~16'h0200 : ~16'h0)) == 16'h0) &&
                    (drv_feat0_q[31:16] == 16'h0));
  wire fok_hi_ok = (drv_feat1_q[15:0] == 16'h0001) && (drv_feat1_q[31:16] == 16'h0);
  assign fok_ok  = fok_lo_ok && fok_hi_ok;
  assign dok_ok  = status_q[3];
  assign qnum_ok = qnum_ok_q;
  assign align_ok = (qdesc_q[3:0] == 4'h0) && !qdrv_q[0] && (qdev_q[1:0] == 2'h0);

  wire d_hi_all1 = (&qdesc_q[31:16]) && (&qdesc_q[47:32]) && (&qdesc_q[63:48]);
  wire a_hi_all1 = (&qdrv_q[31:16])  && (&qdrv_q[47:32])  && (&qdrv_q[63:48]);
  wire u_hi_all1 = (&qdev_q[31:16])  && (&qdev_q[47:32])  && (&qdev_q[63:48]);
  wire [16:0] d_lo17 = {1'b0, qdesc_q[15:0]} + {1'b0, qnum_q[11:0], 4'd0};
  wire [16:0] a_lo17 = {1'b0, qdrv_q[15:0]}  + ({2'd0, qnum_q[13:0], 1'd0} + 17'd6);
  wire [16:0] u_lo17 = {1'b0, qdev_q[15:0]}  + ({1'b0, qnum_q[12:0], 3'd0} + 17'd6);
  wire d_ovf = d_hi_all1 && d_lo17[16] && (|d_lo17[15:0]);
  wire a_ovf = a_hi_all1 && a_lo17[16] && (|a_lo17[15:0]);
  wire u_ovf = u_hi_all1 && u_lo17[16] && (|u_lo17[15:0]);
  assign extent_ok = !d_ovf && !a_ovf && !u_ovf;

  wire cap_we   = capacity_update_i || (status_is0_q && !reset_pend_q);

  // H-PT1 Domain 1: AXI-Lite write channel (AW/W/B)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_axi_wr
    if (!rst_ni) begin
      aw_addr_q <= '0; aw_v_q <= 1'b0; w_v_q <= 1'b0;
      b_v_q <= 1'b0; w_data_q <= '0; w_strb_q <= '0; b_resp_q <= '0;
    end else begin
      if (aw_hs) begin
        aw_v_q <= 1'b1; aw_addr_q <= ctrl_req_i.aw.addr[11:0];
      end
      if (w_hs) begin
        w_v_q <= 1'b1;
        w_data_q <= ctrl_req_i.w.data; w_strb_q <= ctrl_req_i.w.strb;
      end
      if (wr_exec) begin
        aw_v_q <= 1'b0; w_v_q <= 1'b0;
        b_v_q <= 1'b1; b_resp_q <= wr_err ? 2'b10 : 2'b00;
      end
      if (b_hs) b_v_q <= 1'b0;
    end
  end

  // H-PT1 Domain 2: AXI-Lite read channel (AR/R, byte-sliced r_data_q)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_axi_rd
    if (!rst_ni) begin
      r_v_q <= 1'b0; r_resp_q <= '0; ar_addr_q <= '0;
    end else begin
      if (ar_hs) begin
        r_v_q <= 1'b1; ar_addr_q <= ar_a; r_resp_q <= rd_err ? 2'b10 : 2'b00;
      end
      if (r_hs) r_v_q <= 1'b0;
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_axird_b
    logic a_b, r_ok_b;
    assign a_b    = ar_hs;
    assign r_ok_b = ar_in_regs ? !((ar_a[1:0] != 2'b00) || reg_rd_err) : ar_in_cfg;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)  r_data_q[b*8 +: 8] <= '0;
      else if (a_b) r_data_q[b*8 +: 8] <= r_ok_b ? (ar_in_regs ? reg_rd_data[b*8 +: 8] : cfg_rd_w[b*8 +: 8]) : 8'h00;
    end
  end

  // H-PT1 Domain 3: capacity snapshot & config generation
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_cap_cfg
    if (!rst_ni) begin
      cap_q <= '0; cfggen_q <= '0;
    end else begin
      if (cap_we) cap_q <= capacity_i;
      if (capacity_update_i) cfggen_q <= cfggen_q + 8'd1;
    end
  end

  // H-PT1 Domain 4: status, reset handshake, epoch, IRQ status & notify pulse
  wire wr_is_notify = wr_reg_en && (aw_a[7:0] == 8'h50);
  wire wr_is_irqack = wr_reg_en && (aw_a[7:0] == 8'h64);
  wire wr_is_status = wr_reg_en && (aw_a[7:0] == 8'h70);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_status_irq
    if (!rst_ni) begin
      status_q <= '0; status_is0_q <= 1'b1; reset_pend_q <= 1'b0;
      irqst_q <= '0; epoch_q <= '0; notify_q <= 1'b0;
    end else begin
      notify_q <= wr_is_notify && wr_data_z && status_q[2] && qready_q && !status_q[6];
      if (rst_done) begin
        status_q <= '0; status_is0_q <= 1'b1; reset_pend_q <= 1'b0;
        irqst_q <= '0; epoch_q <= epoch_q + 8'd1;
      end else begin
        if (used_event_i) irqst_q[0] <= 1'b1;
        if (ring_fault_i) begin
          irqst_q[1] <= 1'b1; status_q[6] <= 1'b1; status_is0_q <= 1'b0;
        end
        if (capacity_update_i) irqst_q[1] <= 1'b1;
        if (wr_is_irqack) begin
          irqst_q <= (irqst_q & ~wr_data[1:0]) |
                     {capacity_update_i | ring_fault_i, used_event_i};
        end
        if (wr_is_status) begin
          if (wr_data_z) begin
            reset_pend_q <= 1'b1;
          end else begin
            status_q[0] <= status_q[0] | nstatus[0];
            status_q[1] <= status_q[1] | nstatus[1];
            if (nstatus[3] && fok_ok) status_q[3] <= 1'b1;
            if (nstatus[2] && dok_ok) status_q[2] <= 1'b1;
            status_q[7] <= status_q[7] | nstatus[7];
            if (nstatus[0] || nstatus[1] || (nstatus[3] && fok_ok) ||
                (nstatus[2] && dok_ok) || nstatus[7]) status_is0_q <= 1'b0;
          end
        end
      end
    end
  end

  // H-PT1 Domain 5: feature & queue selectors (with A134 zero/one flags)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_feat_sel
    if (!rst_ni) begin
      drv_feat0_q <= '0; drv_feat1_q <= '0;
      feat_sel_q <= '0; drv_sel_q <= '0; qsel_q <= '0;
      feat_sel_is0_q <= 1'b1; feat_sel_is1_q <= 1'b0;
      drv_sel_is0_q <= 1'b1; drv_sel_is1_q <= 1'b0; qsel_is0_q <= 1'b1;
    end else if (rst_done) begin
      drv_feat0_q <= '0; drv_feat1_q <= '0;
      feat_sel_q <= '0; drv_sel_q <= '0; qsel_q <= '0;
      feat_sel_is0_q <= 1'b1; feat_sel_is1_q <= 1'b0;
      drv_sel_is0_q <= 1'b1; drv_sel_is1_q <= 1'b0; qsel_is0_q <= 1'b1;
    end else if (wr_reg_en) begin
      case (aw_a[7:0])
        8'h14: begin
          feat_sel_q <= wr_data_sel;
          feat_sel_is0_q <= wr_data_z;
          feat_sel_is1_q <= (wr_data_sel[15:0] == 16'd1) && (wr_data_sel[31:16] == 16'd0);
        end
        8'h20: if (!status_q[3]) begin
          if (drv_sel_is0_q) drv_feat0_q <= wr_data_sel;
          else if (drv_sel_is1_q) drv_feat1_q <= wr_data_sel;
        end
        8'h24: begin
          drv_sel_q <= wr_data_sel;
          drv_sel_is0_q <= wr_data_z;
          drv_sel_is1_q <= (wr_data_sel[15:0] == 16'd1) && (wr_data_sel[31:16] == 16'd0);
        end
        8'h30: begin
          qsel_q <= wr_data_sel;
          qsel_is0_q <= wr_data_z;
        end
        default: ;
      endcase
    end
  end

  // H-PT1 Domain 6: queue ring address, size & ready registers
  wire q_cfg_we = wr_reg_en && qsel_is0_q && !qready_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_queue_cfg
    if (!rst_ni) begin
      qnum_q <= '0; qnum_ok_q <= 1'b0;
      qdesc_q <= '0; qdrv_q <= '0; qdev_q <= '0; qready_q <= 1'b0;
    end else if (rst_done) begin
      qnum_q <= '0; qnum_ok_q <= 1'b0;
      qdesc_q <= '0; qdrv_q <= '0; qdev_q <= '0; qready_q <= 1'b0;
    end else if (q_cfg_we) begin
      case (aw_a[7:0])
        8'h38: begin
          qnum_q <= wr_data_qcfg[15:0];
          qnum_ok_q <= pow2_qnum16(wr_data_qcfg[15:0]);
        end
        8'h44: if (wr_data_qcfg[0] && status_q[3] && !status_q[2] &&
                   qnum_ok && align_ok && extent_ok) qready_q <= 1'b1;
        8'h80: qdesc_q[31:0]  <= wr_data_qcfg;
        8'h84: qdesc_q[63:32] <= wr_data_qcfg;
        8'h90: qdrv_q[31:0]   <= wr_data_qcfg;
        8'h94: qdrv_q[63:32]  <= wr_data_qcfg;
        8'hA0: qdev_q[31:0]   <= wr_data_qcfg;
        8'hA4: qdev_q[63:32]  <= wr_data_qcfg;
        default: ;
      endcase
    end
  end

  // Pause new transactions, not the missing half of an accepted write.
  assign ctrl_resp_o.aw_ready = aw_rdy_w;
  assign ctrl_resp_o.w_ready = w_rdy_w;
  assign inflight_o = aw_v_q || w_v_q || b_v_q || r_v_q || reset_pend_q;
  assign ctrl_resp_o.b_valid = b_v_q;
  assign ctrl_resp_o.b.resp = b_resp_q;
  assign ctrl_resp_o.ar_ready = ar_rdy_w;
  assign ctrl_resp_o.r_valid = r_v_q;
  assign ctrl_resp_o.r.data = r_data_q;
  assign ctrl_resp_o.r.resp = r_resp_q;

  // Simulation-only register trace, enabled by +g6lc_virtio_mmio_trace.
  // pragma translate_off
`ifndef SYNTHESIS
  bit trace_en;
  initial trace_en = $test$plusargs("g6lc_virtio_mmio_trace");
  always @(posedge clk_i) begin
    if (trace_en && rst_ni) begin
      if (wr_go && !b_v_q)
        $display("[virtio-mmio] t=%0t W a=%03h d=%08h strb=%h err=%0d rpend=%0d status=%02h",
                 $time, aw_a, wr_data, wr_strb, wr_err, reset_pend_q, status_q);
      if (ctrl_req_i.ar_valid && ctrl_resp_o.ar_ready)
        $display("[virtio-mmio] t=%0t R a=%03h d=%08h err=%0d status=%02h",
                 $time, ctrl_req_i.ar.addr[11:0], rd_data, rd_err, status_q);
      if (reset_pend_q && dma_idle_i)
        $display("[virtio-mmio] t=%0t reset complete", $time);
    end
  end
`endif
  // pragma translate_on
endmodule
