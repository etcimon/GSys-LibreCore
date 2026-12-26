// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// W9 APU virtio-pci transport block: a VirtIO 1.2 Modern PCIe Type-0
// Function for virtio-gpu (VID=0x1AF4, DID=0x1050, Class=0x038000 Display
// Controller) plus the BAR4 modern-virtio register window, and a drop-in
// backend seam matching g6lc_apu_vgsys (apu_vq_state_t queue snapshots,
// queue_enable / notify_pending doorbells, the level reset_req/reset_done
// handshake, used-buffer + scanout-flush interrupt events, and the
// apu_vg_scanout_t display telemetry).
//
// The module owns only the guest-visible PCIe config space, the four
// virtio-pci capability regions (common_cfg / notify / isr / device_cfg),
// feature negotiation, queue programming, MSI-X/INTx interrupt generation
// and the device-reset handshake.  Command decode, resource lifetime and
// virgl semantics stay in the protected firmware / vgsys backend.
//
// Interplay: guest PCIe ==> cfg_*/bar_* ; guest virtqueue programming ==>
// vq_state_o / queue_enable_o / notify_pending_o ; backend used-ring and
// scanout events <== used_valid_i / scanout_i / scanout_flush_i.
// See AGENTS-impl-interplays.md.

module g6lc_apu_virtio_pci
  import g6lc_apu_pkg::*;
  import g6lc_apu_vg_pkg::*;
#(
    parameter bit               Enable        = 1'b0,
    parameter int unsigned      NumQueues     = 2,
    parameter int unsigned      QueueMaxSize  = 256,
    parameter int unsigned      NumScanouts   = 1,
    parameter int unsigned      NumCapsets    = 2,
    parameter logic [63:0]      DeviceFeatures = 64'h0000_0001_0000_003F
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        testmode_i,

    // ---- PCIe Type-0 configuration space (256 B / 64-word, 1-cycle) ----
    input  logic        cfg_req_i,
    input  logic        cfg_we_i,
    input  logic [7:0]  cfg_addr_i,     // byte offset 0x00..0xFC, word aligned
    input  logic [31:0] cfg_wdata_i,
    input  logic [3:0]  cfg_wstrb_i,
    output logic [31:0] cfg_rdata_o,
    output logic        cfg_rvalid_o,

    // ---- BAR4 MMIO modern virtio register space (16 KiB window) ----
    input  logic        bar_req_i,
    input  logic        bar_we_i,
    input  logic [13:0] bar_addr_i,     // byte offset inside the 16 KiB BAR
    input  logic [31:0] bar_wdata_i,
    input  logic [3:0]  bar_wstrb_i,
    output logic [31:0] bar_rdata_o,
    output logic        bar_rvalid_o,

    // ---- backend g6lc_apu_vgsys queue & reset seam ----
    output apu_vq_state_t            vq_state_o   [NumQueues],
    output logic [NumQueues-1:0]     queue_enable_o,
    output logic [NumQueues-1:0]     notify_pending_o,
    input  logic [NumQueues-1:0]     notify_clear_i,
    output logic                     reset_req_o,
    input  logic                     reset_done_i,
    input  logic                     used_valid_i,
    input  logic [15:0]              used_qid_i,

    // ---- display scanout seam (g6lc_apu_vg_pkg::apu_vg_scanout_t) ----
    input  apu_vg_scanout_t          scanout_i,
    input  logic                     scanout_flush_i,

    // ---- interrupt outputs ----
    output logic                     irq_o,        // legacy INTx
    output logic                     msix_req_o,   // 1-cycle MSI-X pulse
    output logic [15:0]              msix_vec_o
);

  localparam int unsigned QidWidth = (NumQueues > 1) ? $clog2(NumQueues) : 1;
  // MSI-X table carries one vector per queue plus one config vector.
  localparam int unsigned MsixTableSize = NumQueues + 1;
  localparam logic [15:0]  MSIX_NONE = 16'hFFFF;
  localparam logic [15:0]  CFG_VEC   = {8'h0, MsixTableSize[7:0]}; // config vector = NumQueues

  // virtio device-status bits (VirtIO 1.2 §2.1)
  localparam logic [7:0] VST_ACK      = 8'h01;
  localparam logic [7:0] VST_DRIVER   = 8'h02;
  localparam logic [7:0] VST_DRIVER_OK= 8'h04;
  localparam logic [7:0] VST_FEAT_OK  = 8'h08;
  localparam logic [7:0] VST_NEED_RST = 8'h40;
  localparam logic [7:0] VST_FAILED   = 8'h80;
  localparam logic [7:0] VST_DMASK    = VST_ACK | VST_DRIVER | VST_DRIVER_OK |
                                      VST_FEAT_OK | VST_FAILED;
  // PCIe command register writable bits: MemSpaceEn(1)|BusMaster(2)|IntDis(10)
  localparam logic [15:0] PCMD_WMASK  = 16'h0406;
  // BAR4 sizing: 16 KiB mask, 64-bit prefetchable type nibble = 0xC
  localparam logic [31:0] BAR4_MASK   = 32'hFFFF_C000;
  localparam logic [31:0] BAR4_TYPE   = 32'h0000_000C;
  localparam logic [31:0] BAR4_PROBE  = 32'hFFFF_C00C;

  // ======================================================================
  // helpers
  // ======================================================================
  // expand a 4-bit byte-enable into a 32-bit byte mask (wstrb[0]=LSB);
  // each element is one enabled byte (8'hFF) so the concat is exactly 32b.
  function automatic logic [31:0] wbmask(input logic [3:0] s);
    wbmask = {s[3] ? 8'hFF : 8'h0,
              s[2] ? 8'hFF : 8'h0,
              s[1] ? 8'hFF : 8'h0,
              s[0] ? 8'hFF : 8'h0};
  endfunction
  // 16-bit byte-enable masks for the low (wstrb[1:0]) and high (wstrb[3:2])
  // halfwords of a common_cfg dword.
  function automatic logic [15:0] wm16l(input logic [3:0] s);
    wm16l = {s[1] ? 8'hFF : 8'h0, s[0] ? 8'hFF : 8'h0};
  endfunction
  function automatic logic [15:0] wm16h(input logic [3:0] s);
    wm16h = {s[3] ? 8'hFF : 8'h0, s[2] ? 8'hFF : 8'h0};
  endfunction

  function automatic bit pw2(input logic [15:0] v);
    pw2 = (v != 16'h0) && ((v & (v - 16'd1)) == 16'h0);
  endfunction

  if (Enable) begin : gen_on

    // ==================================================================
    // state
    // ==================================================================
    // ---- PCIe config-space writable state ----
    logic [15:0] pci_cmd_q;
    logic [15:0] irq_line_q;
    logic [31:0] bar4_lo_q, bar4_hi_q;
    logic        bar4_probe_q;
    logic        msix_en_q, msix_fmask_q;

    // ---- virtio common_cfg state ----
    logic [1:0]  dev_feat_sel_q, drv_feat_sel_q;
    logic [63:0] drv_feat_q;
    logic [7:0]  dev_status_q;
    logic [7:0]  cfg_gen_q;
    logic [15:0] queue_sel_q;
    logic        needs_reset_q;

    // per-queue programmed state (plain arrays; vq_state_o assembled below)
    logic [63:0] q_desc [NumQueues];
    logic [63:0] q_avail[NumQueues];
    logic [63:0] q_used [NumQueues];
    logic [15:0] q_num  [NumQueues];
    logic        q_ready[NumQueues];
    logic [15:0] q_msix_vec_q[NumQueues];

    // ---- notify / ISR / events ----
    logic [NumQueues-1:0] notify_pending_q;
    logic [1:0]           isr_q;
    logic [31:0]          events_read_q;

    // ---- reset handshake ----
    logic        reset_pending_q;
    logic [11:0] rst_wait_q;

    // registered 1-cycle read responses
    logic [31:0] cfg_rdata_q;
    logic        cfg_rvalid_q;
    logic [31:0] bar_rdata_q;
    logic        bar_rvalid_q;

    // ==================================================================
    // derived / combinational
    // ==================================================================
    logic        device_live, features_ok_w, intx_disable;

    assign intx_disable = pci_cmd_q[10];
    assign features_ok_w = ((drv_feat_q & ~DeviceFeatures) == 64'h0) &&
                           drv_feat_q[32];
    assign device_live = rst_ni && (dev_status_q & VST_DRIVER_OK) != 0 &&
                         (dev_status_q & VST_FAILED) == 0 &&
                         !needs_reset_q && !reset_pending_q;

    for (genvar q = 0; q < NumQueues; q++) begin : gen_vq_out
      // apu_vq_state_t packed layout: {desc, avail, used, num, ready}
      assign vq_state_o[q]     = {q_desc[q], q_avail[q], q_used[q],
                                  q_num[q], q_ready[q]};
      assign queue_enable_o[q] = device_live && q_ready[q] &&
                                 !reset_pending_q;
    end
    assign notify_pending_o = notify_pending_q & queue_enable_o;
    assign reset_req_o      = reset_pending_q;
    assign irq_o = (|isr_q) && !msix_en_q && !intx_disable;

    // ==================================================================
    // PCIe configuration-space read
    // ==================================================================
    function automatic logic [31:0] cfg_read(input logic [5:0] w);
      unique case (w)
        6'd0:  cfg_read = {16'h1050, 16'h1AF4};                 // DID,VID
        6'd1:  cfg_read = {16'h0010, pci_cmd_q};                 // status|cmd
        6'd2:  cfg_read = {24'h038000, 8'h01};                   // class|rev
        6'd3:  cfg_read = 32'h0000_0000;                         // header type 0
        6'd8:  cfg_read = bar4_probe_q ? BAR4_PROBE
                   : (bar4_lo_q & BAR4_MASK) | BAR4_TYPE;        // BAR4 lo
        6'd9:  cfg_read = bar4_probe_q ? 32'hFFFF_FFFF
                   : bar4_hi_q;                                  // BAR4 hi
        6'd11: cfg_read = 32'h1AF4_0010;                         // subsys
        6'd13: cfg_read = 32'h0000_0040;                         // cap ptr ->0x40
        6'd15: cfg_read = {8'h00, 8'h00, 8'h01, irq_line_q[7:0]};// int line/pin
        // ---- linked virtio capability list ----
        6'd16: cfg_read = 32'h01_10_50_09;  // COMMON_CFG next50 len10 type1
        6'd17: cfg_read = 32'h0000_0004;    //   bar=4
        6'd18: cfg_read = 32'h0000_0000;    //   offset 0x0000
        6'd19: cfg_read = 32'h0000_1000;    //   length 0x1000
        6'd20: cfg_read = 32'h02_14_64_09;  // NOTIFY_CFG  next64 len14 type2
        6'd21: cfg_read = 32'h0000_0004;    //   bar=4
        6'd22: cfg_read = 32'h0000_1000;    //   offset 0x1000
        6'd23: cfg_read = 32'h0000_1000;    //   length 0x1000
        6'd24: cfg_read = 32'h0000_0004;    //   notify_off_multiplier=4
        6'd25: cfg_read = 32'h03_10_74_09;  // ISR_CFG     next74 len10 type3
        6'd26: cfg_read = 32'h0000_0004;    //   bar=4
        6'd27: cfg_read = 32'h0000_2000;    //   offset 0x2000
        6'd28: cfg_read = 32'h0000_1000;    //   length 0x1000
        6'd29: cfg_read = 32'h04_10_84_09;  // DEVICE_CFG  next84 len10 type4
        6'd30: cfg_read = 32'h0000_0004;    //   bar=4
        6'd31: cfg_read = 32'h0000_3000;    //   offset 0x3000
        6'd32: cfg_read = 32'h0000_1000;    //   length 0x1000
        6'd33: cfg_read = {msix_en_q, msix_fmask_q, 3'b000,
                           MsixTableSize[10:8], MsixTableSize[7:0],
                           8'h00, 8'h11};   // MSI-X cap: msg_ctrl|next|id
        6'd34: cfg_read = 32'h0000_0000;    //   table_offset (BAR0+0)
        6'd35: cfg_read = 32'h0000_0000;    //   pba_offset
        default: cfg_read = 32'h0000_0000;
      endcase
    endfunction

    // ==================================================================
    // BAR4 decode
    // ==================================================================
    wire [1:0]   bar_region = bar_addr_i[13:12];
    wire [11:0]  bar_off    = bar_addr_i[11:0];
    wire [3:0]   c_dw       = bar_off[5:2];        // common_cfg dword index
    wire         c_valid    = (bar_off[11:6] == 6'h0);
    wire [9:0]   n_dw       = bar_off[11:2];       // notify dword slot
    wire [5:0]   d_dw       = bar_off[7:2];        // device_cfg dword index
    wire         d_in_range = (bar_off[11:6] == 6'h0);

    logic qsel_ok_w;
    logic [QidWidth-1:0] qsel_idx_w;
    assign qsel_ok_w  = queue_sel_q < NumQueues;
    assign qsel_idx_w = queue_sel_q[QidWidth-1:0];

    function automatic logic [31:0] common_read(input logic [3:0] dw);
      unique case (dw)
        4'd0:  common_read = {30'h0, dev_feat_sel_q[1:0]};
        4'd1:  common_read = (dev_feat_sel_q == 2'd0) ? DeviceFeatures[31:0]
                       : (dev_feat_sel_q == 2'd1) ? DeviceFeatures[63:32]
                       : 32'h0;
        4'd2:  common_read = {30'h0, drv_feat_sel_q[1:0]};
        4'd3:  common_read = (drv_feat_sel_q == 2'd0) ? drv_feat_q[31:0]
                       : (drv_feat_sel_q == 2'd1) ? drv_feat_q[63:32]
                       : 32'h0;
        4'd4:  common_read = {NumQueues[15:0], MSIX_NONE};   // num_q|msix_cfg
        4'd5:  common_read = {queue_sel_q, cfg_gen_q, dev_status_q};
        4'd6:  common_read = qsel_ok_w ? {q_msix_vec_q[qsel_idx_w],
                                         q_num[qsel_idx_w]} : 32'h0;
        4'd7:  common_read = qsel_ok_w ? {queue_sel_q,
                                         {15'h0, q_ready[qsel_idx_w]}} : 32'h0;
        4'd8:  common_read = qsel_ok_w ? q_desc[qsel_idx_w][31:0]  : 32'h0;
        4'd9:  common_read = qsel_ok_w ? q_desc[qsel_idx_w][63:32] : 32'h0;
        4'd10: common_read = qsel_ok_w ? q_avail[qsel_idx_w][31:0] : 32'h0;
        4'd11: common_read = qsel_ok_w ? q_avail[qsel_idx_w][63:32]: 32'h0;
        4'd12: common_read = qsel_ok_w ? q_used[qsel_idx_w][31:0]  : 32'h0;
        4'd13: common_read = qsel_ok_w ? q_used[qsel_idx_w][63:32] : 32'h0;
        default: common_read = 32'h0;
      endcase
    endfunction

    function automatic logic [31:0] devcfg_read(input logic [5:0] dw);
      unique case (dw)
        6'd0:  devcfg_read = events_read_q;                  // events_read
        6'd1:  devcfg_read = 32'h0;                          // events_clear RO
        6'd2:  devcfg_read = {30'h0, NumScanouts[1:0]};      // num_scanouts
        6'd3:  devcfg_read = {30'h0, NumCapsets[1:0]};       // num_capsets
        6'd4:  devcfg_read = {31'h0, scanout_i.enabled};     // telemetry
        6'd5:  devcfg_read = scanout_i.res_id;
        6'd6:  devcfg_read = scanout_i.base_addr[31:0];
        6'd7:  devcfg_read = scanout_i.base_addr[63:32];
        6'd8:  devcfg_read = scanout_i.stride;
        6'd9:  devcfg_read = {scanout_i.height, scanout_i.width};
        6'd10: devcfg_read = {scanout_i.rect_y, scanout_i.rect_x};
        6'd11: devcfg_read = {8'h0, scanout_i.format, scanout_i.flush_seq};
        default: devcfg_read = 32'h0;
      endcase
    endfunction

    // BAR4 combinational read data -> registered into bar_rdata_q
    logic [31:0] bar_rd_data;
    always_comb begin
      bar_rd_data = 32'h0;
      unique case (bar_region)
        2'b00: bar_rd_data = (c_valid && (c_dw <= 4'd13))
                              ? common_read(c_dw) : 32'h0;
        2'b01: bar_rd_data = 32'h0;                 // notify: write-only
        2'b10: bar_rd_data = (bar_off == 12'h000)
                              ? {30'h0, isr_q} : 32'h0;   // ISR status
        2'b11: bar_rd_data = (d_in_range && (d_dw <= 6'd11))
                              ? devcfg_read(d_dw) : 32'h0;
        default: bar_rd_data = 32'h0;
      endcase
    end
    assign bar_rdata_o  = bar_rdata_q;
    assign bar_rvalid_o = bar_rvalid_q;
    assign cfg_rdata_o  = cfg_rdata_q;
    assign cfg_rvalid_o = cfg_rvalid_q;

    // ==================================================================
    // combinational write-decode helpers
    // ==================================================================
    // device_status write (common dw5 byte0) + transition legality
    logic       status_we_w, st_bad_w, dev_reset_w;
    logic [7:0] st_req_w, status_next_w, status_wr_data;
    assign status_we_w    = bar_req_i && bar_we_i && (bar_region == 2'b00) &&
                            c_valid && (c_dw == 4'd5) && bar_wstrb_i[0];
    assign status_wr_data = bar_wdata_i[7:0];
    assign st_req_w       = status_wr_data & VST_DMASK;
    // status==0 is the device-reset write, not a "bad" transition; only
    // non-zero writes are subject to the cumulative-bit legality rules.
    assign st_bad_w       = (status_wr_data != 8'h0) &&
        (((dev_status_q & ~st_req_w) != 8'h0) ||
         (((st_req_w & VST_DRIVER)   != 0) && ((st_req_w & VST_ACK) == 0)) ||
         (((st_req_w & VST_FEAT_OK)  != 0) &&
          ((st_req_w & (VST_ACK | VST_DRIVER)) != (VST_ACK | VST_DRIVER))) ||
         (((st_req_w & VST_DRIVER_OK)!= 0) && ((dev_status_q & VST_FEAT_OK) == 0)));
    assign status_next_w  = st_bad_w ? dev_status_q : st_req_w;
    // reset = status written to 0 after having been non-zero
    assign dev_reset_w    = status_we_w && (status_wr_data == 8'h0) &&
                            (dev_status_q != 8'h0) && !st_bad_w;

    // queue-config sanity for the selected queue (enable gating)
    logic qcfg_ok_w;
    assign qcfg_ok_w = qsel_ok_w && pw2(q_num[qsel_idx_w]) &&
                       (q_num[qsel_idx_w] <= QueueMaxSize[15:0]) &&
                       (q_num[qsel_idx_w] != 16'h0) &&
                       (q_desc[qsel_idx_w][3:0] == 4'h0) &&
                       (q_avail[qsel_idx_w][0] == 1'b0) &&
                       (q_used[qsel_idx_w][1:0] == 2'b00);

    // illegal access -> DEVICE_NEEDS_RESET (sticky until reset):
    //   * bad device_status transition
    //   * queue register write with out-of-range queue_select
    //   * queue_enable=1 on a queue whose rings/size fail qcfg_ok_w
    wire qen_bad_w = bar_req_i && bar_we_i && (bar_region == 2'b00) &&
                     c_valid && (c_dw == 4'd7) &&
                     (bar_wstrb_i[1] || bar_wstrb_i[0]) &&
                     bar_wdata_i[0] && !qcfg_ok_w;
    wire illegal_w;
    assign illegal_w =
        (status_we_w && st_bad_w) || qen_bad_w ||
        (bar_req_i && bar_we_i && (bar_region == 2'b00) && c_valid &&
         ((c_dw >= 4'd6 && c_dw <= 4'd13) && !qsel_ok_w));

    // notify doorbell decode: slot = offset/4 within region1 (mult=4);
    // fallback = wdata[15:0] queue index.
    wire notify_wr_w = bar_req_i && bar_we_i && (bar_region == 2'b01);
    wire notify_slot_ok = (n_dw < NumQueues);
    wire [QidWidth-1:0] notify_q_w =
        notify_slot_ok ? n_dw[QidWidth-1:0]
        : (bar_wdata_i[15:0] < NumQueues) ? bar_wdata_i[QidWidth-1:0] : '0;
    wire notify_q_ok = notify_wr_w && (notify_slot_ok ||
                    (bar_wdata_i[15:0] < NumQueues));
    wire notify_go_w = notify_q_ok && device_live &&
                       q_ready[notify_q_w] && !reset_pending_q;

    // device-cfg events_clear write (W1C) at region3 offset 0x04
    wire devcfg_clr_wr = bar_req_i && bar_we_i && (bar_region == 2'b11) &&
                         d_in_range && (d_dw == 6'd1);

    // ISR read-and-clear (region2 offset 0)
    wire isr_rd_w = bar_req_i && !bar_we_i && (bar_region == 2'b10) &&
                    (bar_off == 12'h000);

    // event set/clear masks (combinational next-values)
    logic [1:0] isr_set_w, isr_clr_w;
    logic [31:0] ev_set_w, ev_clr_w;
    logic used_ok_w;
    assign used_ok_w = used_valid_i && (used_qid_i < NumQueues) &&
                       queue_enable_o[used_qid_i[QidWidth-1:0]];
    assign isr_set_w = {scanout_flush_i, used_ok_w};
    assign isr_clr_w = isr_rd_w ? 2'b11 : 2'b00;
    assign ev_set_w  = scanout_flush_i ? 32'h1 : 32'h0;
    assign ev_clr_w  = devcfg_clr_wr ? bar_wdata_i : 32'h0;

    // MSI-X pulse + vector (registered 1-cycle)
    logic msix_pulse_w;
    logic [15:0] msix_vec_w;
    logic [15:0] used_vec_w;
    assign used_vec_w = (used_qid_i < NumQueues &&
                         q_msix_vec_q[used_qid_i[QidWidth-1:0]] != MSIX_NONE)
                        ? q_msix_vec_q[used_qid_i[QidWidth-1:0]] : CFG_VEC;
    assign msix_vec_w  = used_ok_w ? used_vec_w : CFG_VEC;
    assign msix_pulse_w= msix_en_q && (used_ok_w || scanout_flush_i);

    // ==================================================================
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_regs
      if (!rst_ni) begin
        pci_cmd_q      <= '0;
        irq_line_q     <= '0;
        bar4_lo_q      <= '0;
        bar4_hi_q      <= '0;
        bar4_probe_q   <= 1'b0;
        msix_en_q      <= 1'b0;
        msix_fmask_q   <= 1'b0;
        dev_feat_sel_q <= '0;
        drv_feat_sel_q <= '0;
        drv_feat_q     <= '0;
        dev_status_q   <= '0;
        cfg_gen_q      <= '0;
        queue_sel_q    <= '0;
        needs_reset_q  <= 1'b0;
        for (int q = 0; q < NumQueues; q++) begin
          q_desc[q]      <= '0;
          q_avail[q]     <= '0;
          q_used[q]      <= '0;
          q_num[q]       <= '0;
          q_ready[q]     <= 1'b0;
          q_msix_vec_q[q]<= MSIX_NONE;
        end
        notify_pending_q<= '0;
        isr_q          <= '0;
        events_read_q  <= '0;
        reset_pending_q<= 1'b0;
        rst_wait_q     <= '0;
        cfg_rdata_q    <= '0;
        cfg_rvalid_q   <= 1'b0;
        bar_rdata_q    <= '0;
        bar_rvalid_q   <= 1'b0;
        msix_req_o     <= 1'b0;
        msix_vec_o     <= '0;
      end else begin
        // ---------------- registered 1-cycle reads ----------------
        cfg_rvalid_q <= cfg_req_i;
        if (cfg_req_i && !cfg_we_i)
          cfg_rdata_q <= cfg_read(cfg_addr_i[7:2]);
        bar_rvalid_q <= bar_req_i;
        bar_rdata_q  <= bar_rd_data;

        // ---------------- MSI-X pulse (1 cycle) ----------------
        msix_req_o <= msix_pulse_w;
        msix_vec_o <= msix_vec_w;

        // ---------------- reset handshake ----------------
        if (dev_reset_w) begin
          reset_pending_q <= 1'b1;
          rst_wait_q      <= '0;
          dev_status_q    <= 8'h0;
          isr_q           <= 2'b00;
          notify_pending_q<= '0;
        end else if (reset_pending_q) begin
          rst_wait_q <= rst_wait_q + 12'd1;
          if (reset_done_i || (&rst_wait_q)) begin
            for (int q = 0; q < NumQueues; q++) begin
              q_desc[q]      <= '0;
              q_avail[q]     <= '0;
              q_used[q]      <= '0;
              q_num[q]       <= '0;
              q_ready[q]     <= 1'b0;
              q_msix_vec_q[q]<= MSIX_NONE;
            end
            notify_pending_q<= '0;
            isr_q          <= '0;
            events_read_q  <= '0;
            dev_status_q   <= '0;
            dev_feat_sel_q <= '0;
            drv_feat_sel_q <= '0;
            drv_feat_q     <= '0;
            queue_sel_q    <= '0;
            needs_reset_q  <= '0;
            cfg_gen_q      <= '0;
            reset_pending_q<= 1'b0;
            rst_wait_q     <= '0;
          end
        end else begin
          // ---------------- normal operation ----------------

          // ---- PCIe config-space writes ----
          if (cfg_req_i && cfg_we_i) begin
            unique case (cfg_addr_i[7:2])
              6'd1: begin // {status,cmd}: update writable cmd bits
                if (cfg_wstrb_i[0])
                  pci_cmd_q[7:0]  <= (pci_cmd_q[7:0]  & ~PCMD_WMASK[7:0])  |
                                     (cfg_wdata_i[7:0]  & PCMD_WMASK[7:0]);
                if (cfg_wstrb_i[1])
                  pci_cmd_q[15:8] <= (pci_cmd_q[15:8] & ~PCMD_WMASK[15:8]) |
                                     (cfg_wdata_i[15:8] & PCMD_WMASK[15:8]);
              end
              6'd8: begin // BAR4 low: sizing probe or base
                if ((cfg_wstrb_i == 4'hF) && (cfg_wdata_i == 32'hFFFF_FFFF))
                  bar4_probe_q <= 1'b1;
                else begin
                  bar4_probe_q <= 1'b0;
                  bar4_lo_q    <= (bar4_lo_q & ~wbmask(cfg_wstrb_i)) |
                                  (cfg_wdata_i & wbmask(cfg_wstrb_i) & BAR4_MASK);
                end
              end
              6'd9: begin // BAR4 high
                bar4_probe_q <= 1'b0;
                bar4_hi_q    <= (bar4_hi_q & ~wbmask(cfg_wstrb_i)) |
                                (cfg_wdata_i & wbmask(cfg_wstrb_i));
              end
              6'd15: if (cfg_wstrb_i[0]) irq_line_q[7:0] <= cfg_wdata_i[7:0];
              6'd33: begin // MSI-X msg_ctrl: enable(bit31)/funmmask(bit30)
                if (cfg_wstrb_i[3]) begin
                  msix_en_q    <= cfg_wdata_i[31];
                  msix_fmask_q <= cfg_wdata_i[30];
                end
              end
              default: ;
            endcase
          end

          // ---- BAR4 writes ----
          if (bar_req_i && bar_we_i) begin
            if (bar_region == 2'b00 && c_valid) begin
              unique case (c_dw)
                4'd0: if (bar_wstrb_i == 4'hF) dev_feat_sel_q <= bar_wdata_i[1:0];
                4'd2: if (bar_wstrb_i == 4'hF) drv_feat_sel_q <= bar_wdata_i[1:0];
                4'd3: if (bar_wstrb_i == 4'hF) begin
                  if (drv_feat_sel_q == 2'd0)      drv_feat_q[31:0]  <= bar_wdata_i;
                  else if (drv_feat_sel_q == 2'd1) drv_feat_q[63:32] <= bar_wdata_i;
                end
                4'd5: begin // {queue_sel, cfg_gen(RO), device_status}
                  if (bar_wstrb_i[3] || bar_wstrb_i[2])
                    queue_sel_q <= bar_wdata_i[31:16];
                  if (status_we_w && !st_bad_w) begin
                    if ((st_req_w & VST_FEAT_OK) != 0 && !features_ok_w)
                      dev_status_q <= st_req_w & ~(VST_FEAT_OK | VST_DRIVER_OK);
                    else
                      dev_status_q <= status_next_w;
                  end
                end
                4'd6: if (qsel_ok_w) begin // {q_msix_vec, q_size}
                  if (bar_wstrb_i[1] || bar_wstrb_i[0])
                    q_num[qsel_idx_w] <=
                        (q_num[qsel_idx_w] & ~wm16l(bar_wstrb_i)) |
                        (bar_wdata_i[15:0] & wm16l(bar_wstrb_i));
                  if (bar_wstrb_i[3] || bar_wstrb_i[2])
                    q_msix_vec_q[qsel_idx_w] <=
                        (q_msix_vec_q[qsel_idx_w] & ~wm16h(bar_wstrb_i)) |
                        (bar_wdata_i[31:16] & wm16h(bar_wstrb_i));
                end
                4'd7: if (qsel_ok_w && (bar_wstrb_i[1] || bar_wstrb_i[0]))
                  q_ready[qsel_idx_w] <= bar_wdata_i[0];
                4'd8:  if (qsel_ok_w) q_desc[qsel_idx_w][31:0]  <=
                        (q_desc[qsel_idx_w][31:0] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                4'd9:  if (qsel_ok_w) q_desc[qsel_idx_w][63:32] <=
                        (q_desc[qsel_idx_w][63:32] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                4'd10: if (qsel_ok_w) q_avail[qsel_idx_w][31:0] <=
                        (q_avail[qsel_idx_w][31:0] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                4'd11: if (qsel_ok_w) q_avail[qsel_idx_w][63:32] <=
                        (q_avail[qsel_idx_w][63:32] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                4'd12: if (qsel_ok_w) q_used[qsel_idx_w][31:0]  <=
                        (q_used[qsel_idx_w][31:0] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                4'd13: if (qsel_ok_w) q_used[qsel_idx_w][63:32] <=
                        (q_used[qsel_idx_w][63:32] & ~wbmask(bar_wstrb_i)) |
                        (bar_wdata_i & wbmask(bar_wstrb_i));
                default: ;
              endcase
            end else if (bar_region == 2'b11 && devcfg_clr_wr) begin
              events_read_q <= (events_read_q & ~bar_wdata_i) | ev_set_w;
            end
          end

          // ---- notify / ISR / events / config_generation ----
          // notify set (set wins over a same-cycle clear)
          notify_pending_q <= (notify_pending_q & ~notify_clear_i) |
                              (notify_go_w ? (NumQueues'(1) << notify_q_w) : '0);
          // ISR: set new events, read-and-clear old
          isr_q <= isr_set_w | (isr_q & ~isr_clr_w);
          // events_read: W1C clear + display-event set
          if (!(bar_req_i && bar_we_i && (bar_region == 2'b11) && devcfg_clr_wr))
            events_read_q <= (events_read_q | ev_set_w);
          // config_generation increments on a display/scanout event
          if (scanout_flush_i) cfg_gen_q <= cfg_gen_q + 8'd1;
          // DEVICE_NEEDS_RESET sticky on illegal access
          if (illegal_w) needs_reset_q <= 1'b1;
        end
      end
    end

    // unused sink
    logic unused_t;
    assign unused_t = testmode_i;

  end else begin : gen_off
    // Enable=0: tie every output to 0, sink every input.
    assign cfg_rdata_o   = 32'h0;
    assign cfg_rvalid_o  = 1'b0;
    assign bar_rdata_o   = 32'h0;
    assign bar_rvalid_o  = 1'b0;
    assign irq_o         = 1'b0;
    assign msix_req_o    = 1'b0;
    assign msix_vec_o    = 16'h0;
    assign reset_req_o   = 1'b0;
    for (genvar q = 0; q < NumQueues; q++) begin : gen_vq_off
      assign vq_state_o[q]      = '0;
      assign queue_enable_o[q]  = 1'b0;
      assign notify_pending_o[q]= 1'b0;
    end
    logic unused_in;
    assign unused_in = clk_i | rst_ni | testmode_i |
        cfg_req_i | cfg_we_i | cfg_addr_i | cfg_wdata_i | cfg_wstrb_i |
        bar_req_i | bar_we_i | bar_addr_i | bar_wdata_i | bar_wstrb_i |
        notify_clear_i | reset_done_i | used_valid_i | used_qid_i |
        scanout_flush_i | scanout_i;
  end

endmodule
