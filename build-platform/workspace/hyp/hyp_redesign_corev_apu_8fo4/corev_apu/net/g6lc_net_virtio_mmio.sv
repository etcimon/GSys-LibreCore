// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// virtio-mmio version-2 transport for one G6LC virtio-net port. This module
// owns the guest-visible register file, modern feature negotiation, queue
// programming state, reset semantics, notifications and interrupt status.
// Virtqueue walking and packet DMA are intentionally separate modules.

module g6lc_net_virtio_mmio #(
    parameter integer NumQueues = 2,
    parameter integer QueueDepth = 256,
    parameter [63:0] DeviceFeatures = 64'h8000_0101_0001_002b,
    parameter [47:0] MacAddress = 48'h02_00_00_00_00_01,
    parameter [31:0] SpeedMbps = 1000,
    parameter [15:0] Mtu = 1500
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        testmode_i,
    input  logic        link_up_i,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [15:0] addr_i,
    input  logic [31:0] wdata_i,
    input  logic [3:0]  wstrb_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,
    output logic        error_o,

    output logic        irq_o,

    output logic [NumQueues*64-1:0] vq_desc_o,
    output logic [NumQueues*64-1:0] vq_avail_o,
    output logic [NumQueues*64-1:0] vq_used_o,
    output logic [NumQueues*16-1:0] vq_num_o,
    output logic [NumQueues-1:0]    vq_ready_o,
    output logic [NumQueues-1:0]    queue_enable_o,
    output logic [NumQueues-1:0]    notify_pending_o,
    input  logic [NumQueues-1:0]    notify_clear_i,
    output logic                    reset_pulse_o,
    output logic                    tx_csum_en_o,
    output logic                    rx_csum_en_o,

    input  logic [NumQueues-1:0]    used_event_i,
    input  logic                    config_event_i,
    output logic [31:0]             debug_status_o
);

  localparam logic [31:0] VIRTIO_MMIO_MAGIC    = 32'h7472_6976;
  localparam logic [31:0] VIRTIO_MMIO_VERSION2 = 32'd2;
  localparam logic [31:0] VIRTIO_DEVICE_NET    = 32'd1;
  localparam logic [31:0] G6LC_VIRTIO_VENDOR   = 32'h4753_4c43;

  localparam logic [15:0] VREG_MAGIC             = 16'h000;
  localparam logic [15:0] VREG_VERSION           = 16'h004;
  localparam logic [15:0] VREG_DEVICE_ID         = 16'h008;
  localparam logic [15:0] VREG_VENDOR_ID         = 16'h00c;
  localparam logic [15:0] VREG_DEVICE_FEATURES   = 16'h010;
  localparam logic [15:0] VREG_DEVICE_FEAT_SEL   = 16'h014;
  localparam logic [15:0] VREG_DRIVER_FEATURES   = 16'h020;
  localparam logic [15:0] VREG_DRIVER_FEAT_SEL   = 16'h024;
  localparam logic [15:0] VREG_QUEUE_SEL         = 16'h030;
  localparam logic [15:0] VREG_QUEUE_NUM_MAX     = 16'h034;
  localparam logic [15:0] VREG_QUEUE_NUM         = 16'h038;
  localparam logic [15:0] VREG_QUEUE_READY       = 16'h044;
  localparam logic [15:0] VREG_QUEUE_NOTIFY      = 16'h050;
  localparam logic [15:0] VREG_INTERRUPT_STATUS  = 16'h060;
  localparam logic [15:0] VREG_INTERRUPT_ACK     = 16'h064;
  localparam logic [15:0] VREG_STATUS            = 16'h070;
  localparam logic [15:0] VREG_QUEUE_DESC_LO     = 16'h080;
  localparam logic [15:0] VREG_QUEUE_DESC_HI     = 16'h084;
  localparam logic [15:0] VREG_QUEUE_AVAIL_LO    = 16'h090;
  localparam logic [15:0] VREG_QUEUE_AVAIL_HI    = 16'h094;
  localparam logic [15:0] VREG_QUEUE_USED_LO     = 16'h0a0;
  localparam logic [15:0] VREG_QUEUE_USED_HI     = 16'h0a4;
  localparam logic [15:0] VREG_QUEUE_RESET       = 16'h0c0;
  localparam logic [15:0] VREG_CONFIG_GENERATION = 16'h0fc;
  localparam logic [15:0] VREG_NET_CONFIG        = 16'h100;

  localparam logic [7:0] VSTATUS_ACKNOWLEDGE        = 8'h01;
  localparam logic [7:0] VSTATUS_DRIVER             = 8'h02;
  localparam logic [7:0] VSTATUS_DRIVER_OK          = 8'h04;
  localparam logic [7:0] VSTATUS_FEATURES_OK        = 8'h08;
  localparam logic [7:0] VSTATUS_DEVICE_NEEDS_RESET = 8'h40;
  localparam logic [7:0] VSTATUS_FAILED             = 8'h80;
  localparam logic [7:0] VSTATUS_DRIVER_MASK        = 8'h8f;

  logic [63:0] vq_desc_q  [0:NumQueues-1];
  logic [63:0] vq_avail_q [0:NumQueues-1];
  logic [63:0] vq_used_q  [0:NumQueues-1];
  logic [15:0] vq_num_q   [0:NumQueues-1];
  logic [NumQueues-1:0] vq_ready_q;
  logic [NumQueues-1:0] vq_num_ok_q;
  logic [NumQueues-1:0] notify_pending_q;
  logic [NumQueues-1:0] queue_reset_pending_q;
  logic [7:0]  status_q;
  logic        needs_reset_q;
  logic [63:0] driver_features_q;
  logic        features_ok_q;
  logic [31:0] device_features_sel_q, driver_features_sel_q, queue_sel_q;
  logic [1:0]  irq_status_q;
  logic         link_up_q;
  logic [31:0] cfg_generation_q;

  logic req_write, req_read, dev_reset, invalid_access, invalid_status;
  logic device_live, driver_present, config_writable, queue_writable, ring_reset_enabled;
  logic queue_reset_sel, queue_stop_sel, qsel_valid;
  logic [7:0] status_next;
  logic [NumQueues-1:0] notify_set;
  logic [1:0] irq_ack, irq_set;
  logic [31:0] read_data;

  // Constant LUT for legal power-of-2 queue sizes (eliminates 32-bit subtractor
  // in (value & (value-1)) == 0, ALGORITHMS-EXPERTS A134/A140).
  function automatic bit pow2_qnum(input logic [31:0] value);
    if (value > 32'(QueueDepth)) return 1'b0;
    unique case (value)
      32'd1, 32'd2, 32'd4, 32'd8, 32'd16, 32'd32,
      32'd64, 32'd128, 32'd256, 32'd512, 32'd1024: return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

  function automatic bit queue_cfg_ok(input integer q);
    return vq_num_ok_q[q] &&
           (|vq_desc_q[q]) && (|vq_avail_q[q]) && (|vq_used_q[q]) &&
           (vq_desc_q[q][3:0] == 4'h0) && (vq_avail_q[q][1:0] == 2'h0) && (vq_used_q[q][1:0] == 2'h0);
  endfunction

  function automatic logic [31:0] cfg_word(input logic [3:0] word_index);
    logic [7:0] mac0, mac1, mac2, mac3, mac4, mac5;
    begin
      // Virtio config bytes are in wire order: mac0 is the first octet on
      // the wire. The parameter is written in conventional MAC notation, so
      // the first octet is the most significant byte. The reverse mapping
      // exposed a multicast wire address (01:00:...) for the default
      // parameter, which Linux rejects with -EADDRNOTAVAIL at dev_open.
      mac0 = MacAddress[47:40]; mac1 = MacAddress[39:32];
      mac2 = MacAddress[31:24]; mac3 = MacAddress[23:16];
      mac4 = MacAddress[15:8];  mac5 = MacAddress[7:0];
      unique case (word_index)
        4'd0: cfg_word = {mac3, mac2, mac1, mac0};
        4'd1: cfg_word = {8'h00, 7'h0, link_up_i, mac5, mac4}; // link-up status at bytes 6..7
        4'd2: cfg_word = {Mtu, 16'(NumQueues/2)};
        4'd3: cfg_word = SpeedMbps;
        4'd4: cfg_word = {24'h0, 8'h01};             // full duplex
        default: cfg_word = 32'h0;
      endcase
    end
  endfunction

  // 16-bit chunked `wdata_i` zero/one checks (<5 FO4!)
  wire wdata_b32_z   = (wdata_i[31:16] == 16'h0);
  wire wdata_b1_z    = (wdata_i[15:8]  == 8'h0);
  wire wdata_hi_zero = wdata_b32_z && (wdata_i[15:1] == 15'h0);
  wire wdata_is_0    = wdata_hi_zero && !wdata_i[0];
  wire wdata_is_1    = wdata_hi_zero &&  wdata_i[0];
  wire wdata_gt_1    = !wdata_hi_zero;

  // Chunked 32-bit queue_sel_q upper-zero check + narrow 8-bit slot decode.
  wire qsel_hi_zero = (queue_sel_q[31:16] == 16'h0) && (queue_sel_q[15:8] == 8'h0);
  logic [NumQueues-1:0] qsel_oh, vq_cfg_ok_v;
  for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_qsel_dec
    assign qsel_oh[gq] = qsel_hi_zero && (queue_sel_q[7:0] == 8'(gq));
    assign vq_cfg_ok_v[gq] = vq_num_ok_q[gq] &&
        (|vq_desc_q[gq]) && (|vq_avail_q[gq]) && (|vq_used_q[gq]) &&
        (vq_desc_q[gq][3:0] == 4'h0) && (vq_avail_q[gq][1:0] == 2'h0) &&
        (vq_used_q[gq][1:0] == 2'h0);
  end
  wire qsel_ready  = |(qsel_oh & vq_ready_q);
  wire qsel_cfg_ok = |(qsel_oh & vq_cfg_ok_v);
  wire qsel_rst_p  = |(qsel_oh & queue_reset_pending_q);

  // Genvar per-bit column OR gathers (replaces A98 loop-carried `for (int qi_r)`!)
  logic [NumQueues-1:0] qsel_rd_oh, qsel_wr_oh;
  logic [15:0] qsel_num;
  logic [63:0] qsel_desc, qsel_avail, qsel_used;
  for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_qsel_rd
    assign qsel_rd_oh[gq] = qsel_hi_zero && (queue_sel_q[7:0] == 8'(gq));
    assign qsel_wr_oh[gq] = qsel_hi_zero && (queue_sel_q[7:0] == 8'(gq));
  end
  for (genvar b = 0; b < 16; b++) begin : gen_qnum_col
    logic [NumQueues-1:0] nc;
    for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_q
      assign nc[gq] = qsel_rd_oh[gq] & vq_num_q[gq][b];
    end
    assign qsel_num[b] = |nc;
  end
  for (genvar b = 0; b < 64; b++) begin : gen_qptr_col
    logic [NumQueues-1:0] dc, ac, uc;
    for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_q
      assign dc[gq] = qsel_rd_oh[gq] & vq_desc_q[gq][b];
      assign ac[gq] = qsel_rd_oh[gq] & vq_avail_q[gq][b];
      assign uc[gq] = qsel_rd_oh[gq] & vq_used_q[gq][b];
    end
    assign qsel_desc[b]  = |dc;
    assign qsel_avail[b] = |ac;
    assign qsel_used[b]  = |uc;
  end

  assign req_write = req_i && we_i && (wstrb_i == 4'hf) && (addr_i[1:0] == 2'b00);
  assign req_read  = req_i && !we_i && (addr_i[1:0] == 2'b00);
  assign rvalid_o  = req_i;
  assign error_o   = req_i && ((addr_i[1:0] != 2'b00) || (we_i && wstrb_i != 4'hf));
  wire qsel_valid_rd = qsel_hi_zero && (queue_sel_q[7:0] < 8'(NumQueues));
  assign qsel_valid  = qsel_hi_zero && (queue_sel_q[7:0] < 8'(NumQueues));
  assign ring_reset_enabled = status_q[3] && driver_features_q[40];
  assign tx_csum_en_o = status_q[3] && driver_features_q[0];
  assign rx_csum_en_o = status_q[3] && driver_features_q[1];
  assign dev_reset = req_write && (addr_i == VREG_STATUS) && wdata_is_0;
  assign config_writable = status_q[3] && !status_q[7] && !needs_reset_q;
  assign queue_writable = qsel_valid && config_writable && !qsel_ready;
  assign queue_reset_sel = req_write && (addr_i == VREG_QUEUE_RESET) &&
                           wdata_is_1 && ring_reset_enabled && qsel_valid;
  assign queue_stop_sel = queue_reset_sel ||
                          (req_write && (addr_i == VREG_QUEUE_READY) &&
                           wdata_is_0 && qsel_valid);
  assign device_live = rst_ni && status_q[2] && !status_q[7] && !needs_reset_q && !dev_reset;
  assign irq_o = |irq_status_q;
  assign debug_status_o = {24'h0, status_q | (needs_reset_q ? VSTATUS_DEVICE_NEEDS_RESET : 8'h0)};
  assign irq_ack = (req_write && addr_i == VREG_INTERRUPT_ACK) ? wdata_i[1:0] : 2'b00;
  assign irq_set[0] = |(used_event_i & queue_enable_o);
  // Config-change interrupts are meaningless before a driver has claimed
  // the device: the probing driver reads the initial configuration (and
  // the generation counter, which still tracks every change) at probe
  // time, so nothing is lost by staying silent. Asserting them anyway is
  // actively hostile on level-triggered interrupt plumbing — the line
  // asserts permanently until the driver's first ACK, which on this
  // integration means the entire pre-kernel boot: OpenSBI's irqchip
  // processing errors on the unowned source and the M-mode boot dies in
  // the trap path (the netboot witness campaign root cause). Gate the
  // sources on DRIVER_OK so the device is inert until claimed.
  assign driver_present = (status_q & VSTATUS_DRIVER_OK) != 0;
  logic link_init_q;
  wire  link_chg_ev = link_init_q && (link_up_i != link_up_q);
  assign irq_set[1] = driver_present &&
                      (config_event_i || link_chg_ev ||
                       (invalid_access && !needs_reset_q));
  assign notify_pending_o = notify_pending_q & queue_enable_o;
  assign reset_pulse_o = dev_reset;

  genvar gi;
  for (gi = 0; gi < NumQueues; gi++) begin : gen_vq_out
    assign vq_desc_o[gi*64 +: 64]  = vq_desc_q[gi];
    assign vq_avail_o[gi*64 +: 64] = vq_avail_q[gi];
    assign vq_used_o[gi*64 +: 64]  = vq_used_q[gi];
    assign vq_num_o[gi*16 +: 16]   = vq_num_q[gi];
    assign vq_ready_o[gi]          = vq_ready_q[gi];
    assign queue_enable_o[gi]      = device_live && vq_ready_q[gi];
  end

  // Parallel config-space read (0x100..0x11f) vs core MMIO read
  wire in_cfg_win = (addr_i[15:5] == 11'h008);
  wire [31:0] cfg_rdata = cfg_word(addr_i[5:2]);
  logic [31:0] mmio_rdata;
  always_comb begin
    mmio_rdata = 32'h0;
    unique case (addr_i)
      VREG_MAGIC: mmio_rdata = VIRTIO_MMIO_MAGIC;
      VREG_VERSION: mmio_rdata = VIRTIO_MMIO_VERSION2;
      VREG_DEVICE_ID: mmio_rdata = VIRTIO_DEVICE_NET;
      VREG_VENDOR_ID: mmio_rdata = G6LC_VIRTIO_VENDOR;
      VREG_DEVICE_FEATURES: begin
        if (device_features_sel_q == 0) mmio_rdata = DeviceFeatures[31:0];
        else if (device_features_sel_q == 1) mmio_rdata = DeviceFeatures[63:32];
      end
      VREG_DEVICE_FEAT_SEL: mmio_rdata = device_features_sel_q;
      VREG_DRIVER_FEATURES: begin
        if (driver_features_sel_q == 0) mmio_rdata = driver_features_q[31:0];
        else if (driver_features_sel_q == 1) mmio_rdata = driver_features_q[63:32];
      end
      VREG_DRIVER_FEAT_SEL: mmio_rdata = driver_features_sel_q;
      VREG_QUEUE_SEL: mmio_rdata = queue_sel_q;
      VREG_QUEUE_NUM_MAX: if (qsel_valid_rd) mmio_rdata = QueueDepth;
      VREG_QUEUE_NUM:     mmio_rdata = {16'h0, qsel_num};
      VREG_QUEUE_READY:   mmio_rdata = {31'h0, qsel_ready};
      VREG_INTERRUPT_STATUS: mmio_rdata = {30'h0, irq_status_q};
      VREG_STATUS: mmio_rdata = debug_status_o;
      VREG_QUEUE_DESC_LO:  mmio_rdata = qsel_desc[31:0];
      VREG_QUEUE_DESC_HI:  mmio_rdata = qsel_desc[63:32];
      VREG_QUEUE_AVAIL_LO: mmio_rdata = qsel_avail[31:0];
      VREG_QUEUE_AVAIL_HI: mmio_rdata = qsel_avail[63:32];
      VREG_QUEUE_USED_LO:  mmio_rdata = qsel_used[31:0];
      VREG_QUEUE_USED_HI:  mmio_rdata = qsel_used[63:32];
      VREG_QUEUE_RESET:
        if (qsel_valid && ring_reset_enabled) mmio_rdata = {31'h0, qsel_rst_p};
      VREG_CONFIG_GENERATION: mmio_rdata = cfg_generation_q;
      default: mmio_rdata = 32'h0;
    endcase
  end
  // Byte-sliced read output mux (breaks 32-load `req_read` / `in_cfg_win` broadcast -> <13 FO4!)
  for (genvar b = 0; b < 4; b++) begin : gen_rdata_b
    logic rc_b, rm_b;
    assign rc_b = req_read &&  in_cfg_win;
    assign rm_b = req_read && !in_cfg_win;
    assign read_data[b*8 +: 8] = ({8{rc_b}} & cfg_rdata[b*8 +: 8]) |
                                 ({8{rm_b}} & mmio_rdata[b*8 +: 8]);
  end
  assign rdata_o = read_data;

  // Explicit non-compound status validation (eliminates BlockingCompound A120).
  wire [7:0] status_cand = wdata_i[7:0] & VSTATUS_DRIVER_MASK;
  wire status_bad_trans = ((status_q & ~status_cand) != 8'h0) ||
                          ((status_cand & VSTATUS_DRIVER) != 8'h0 &&
                           (status_cand & VSTATUS_ACKNOWLEDGE) == 8'h0) ||
                          ((status_cand & VSTATUS_FEATURES_OK) != 8'h0 &&
                           (status_cand & (VSTATUS_ACKNOWLEDGE | VSTATUS_DRIVER)) !=
                           (VSTATUS_ACKNOWLEDGE | VSTATUS_DRIVER)) ||
                          ((status_cand & VSTATUS_DRIVER_OK) != 8'h0 &&
                           (status_q & VSTATUS_FEATURES_OK) == 8'h0);
  wire status_feat_reject = ((status_cand & VSTATUS_FEATURES_OK) != 8'h0) && !features_ok_q;
  wire is_status_wr = req_write && (addr_i == VREG_STATUS) && !wdata_is_0;
  assign invalid_status = is_status_wr && status_bad_trans;
  assign status_next = !is_status_wr     ? status_q :
                       status_bad_trans  ? status_q :
                       status_feat_reject ? (status_cand & ~(VSTATUS_FEATURES_OK | VSTATUS_DRIVER_OK)) :
                       status_cand;

  // Boolean absorption: when `addr_i == VREG_QUEUE_NOTIFY` (0x050), `addr_i != VREG_STATUS`
  // (0x070) holds identically, so `dev_reset` == 0!
  wire is_notify_wr = req_write && (addr_i == VREG_QUEUE_NOTIFY);
  wire dev_live_nfy = rst_ni && status_q[2] && !status_q[7] && !needs_reset_q;
  for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_notify_set
    assign notify_set[gq] = is_notify_wr && dev_live_nfy && vq_ready_q[gq] &&
                            wdata_b32_z && wdata_b1_z && (wdata_i[7:0] == 8'(gq));
  end

  // None of the non-STATUS case addresses equal VREG_STATUS (0x070), and for
  // VREG_STATUS `invalid_status` already requires `!wdata_is_0`, so `invalid_access`
  // never needs `!dev_reset` on its outer guard!
  wire df_sel_gt1 = (driver_features_sel_q[15:1] != 15'h0) || (driver_features_sel_q[31:16] != 16'h0);
  wire qnum_pow2_ok = pow2_qnum(wdata_i);
  always_comb begin
    invalid_access = invalid_status;
    if (req_write) begin
      unique case (addr_i)
        VREG_DRIVER_FEATURES:
          invalid_access = status_q[3] || status_q[2] || status_q[7] || needs_reset_q ||
                           !status_q[1] || (df_sel_gt1 && !wdata_is_0);
        VREG_QUEUE_NUM:
          invalid_access = !queue_writable || !qnum_pow2_ok;
        VREG_QUEUE_DESC_LO, VREG_QUEUE_DESC_HI,
        VREG_QUEUE_AVAIL_LO, VREG_QUEUE_AVAIL_HI,
        VREG_QUEUE_USED_LO, VREG_QUEUE_USED_HI:
          invalid_access = !queue_writable;
        VREG_QUEUE_READY:
          invalid_access = !qsel_valid || wdata_gt_1 ||
                           (wdata_is_1 && (!queue_writable || !qsel_cfg_ok));
        VREG_QUEUE_NOTIFY:
          invalid_access = !(|notify_set);
        VREG_QUEUE_RESET:
          invalid_access = !qsel_valid || wdata_gt_1 || (wdata_is_1 && !ring_reset_enabled);
        default: ;
      endcase
    end
  end

  wire valid_wr = req_write && !dev_reset && !invalid_access;
  // Per-queue replicated `dev_rst_q[gq]` + byte-sliced 192-bit queue ring pointers
  // (breaks >500-load `dev_reset` fanout at L208 -> <13 FO4 AND fixes async sensitivity!)
  // Pre-decode queue pointer register strobes ONCE (removes 48x 16-bit comparators inside gen_vq_ptr_b!)
  wire addr_hi0     = (addr_i[15:8] == 8'h00);
  wire wr_qdesc_lo  = addr_hi0 && (addr_i[7:0] == 8'h80);
  wire wr_qdesc_hi  = addr_hi0 && (addr_i[7:0] == 8'h84);
  wire wr_qavail_lo = addr_hi0 && (addr_i[7:0] == 8'h90);
  wire wr_qavail_hi = addr_hi0 && (addr_i[7:0] == 8'h94);
  wire wr_qused_lo  = addr_hi0 && (addr_i[7:0] == 8'ha0);
  wire wr_qused_hi  = addr_hi0 && (addr_i[7:0] == 8'ha4);

  for (genvar gq = 0; gq < NumQueues; gq++) begin : gen_vq_regs
    wire dev_rst_gq  = req_write && addr_hi0 && (addr_i[7:0] == 8'h70) && wdata_is_0;
    wire gq_writable = config_writable && !vq_ready_q[gq];
    wire q_ptr_wr    = req_write && !dev_rst_gq && gq_writable && qsel_wr_oh[gq];
    wire q_num_wr    = req_write && !dev_rst_gq && gq_writable && qnum_pow2_ok &&
                       addr_hi0 && (addr_i[7:0] == 8'h38) && qsel_wr_oh[gq];
    wire q_rdy_set   = req_write && !dev_rst_gq && addr_hi0 && (addr_i[7:0] == 8'h44) &&
                       wdata_is_1 && gq_writable && vq_cfg_ok_v[gq] && qsel_wr_oh[gq];
    wire q_qrst      = req_write && !dev_rst_gq && addr_hi0 && (addr_i[7:0] == 8'hc0) &&
                       wdata_is_1 && ring_reset_enabled && qsel_wr_oh[gq];
    wire q_stop      = q_qrst ||
                       (req_write && !dev_rst_gq && addr_hi0 && (addr_i[7:0] == 8'h44) &&
                        wdata_is_0 && qsel_wr_oh[gq]);
    for (genvar b = 0; b < 4; b++) begin : gen_vq_ptr_b
      logic clr_b, dl_b, dh_b, al_b, ah_b, ul_b, uh_b;
      assign clr_b = dev_rst_gq || q_qrst;
      assign dl_b  = q_ptr_wr && wr_qdesc_lo;
      assign dh_b  = q_ptr_wr && wr_qdesc_hi;
      assign al_b  = q_ptr_wr && wr_qavail_lo;
      assign ah_b  = q_ptr_wr && wr_qavail_hi;
      assign ul_b  = q_ptr_wr && wr_qused_lo;
      assign uh_b  = q_ptr_wr && wr_qused_hi;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_vq_d
        if (!rst_ni || clr_b) begin end
        if (!rst_ni)      begin vq_desc_q[gq][b*8 +: 8] <= 8'h0; vq_desc_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else if (clr_b)   begin vq_desc_q[gq][b*8 +: 8] <= 8'h0; vq_desc_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else begin
          if (dl_b) vq_desc_q[gq][b*8 +: 8]      <= wdata_i[b*8 +: 8];
          if (dh_b) vq_desc_q[gq][32 + b*8 +: 8] <= wdata_i[b*8 +: 8];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_vq_a
        if (!rst_ni)      begin vq_avail_q[gq][b*8 +: 8] <= 8'h0; vq_avail_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else if (clr_b)   begin vq_avail_q[gq][b*8 +: 8] <= 8'h0; vq_avail_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else begin
          if (al_b) vq_avail_q[gq][b*8 +: 8]      <= wdata_i[b*8 +: 8];
          if (ah_b) vq_avail_q[gq][32 + b*8 +: 8] <= wdata_i[b*8 +: 8];
        end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_vq_u
        if (!rst_ni)      begin vq_used_q[gq][b*8 +: 8] <= 8'h0; vq_used_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else if (clr_b)   begin vq_used_q[gq][b*8 +: 8] <= 8'h0; vq_used_q[gq][32 + b*8 +: 8] <= 8'h0; end
        else begin
          if (ul_b) vq_used_q[gq][b*8 +: 8]      <= wdata_i[b*8 +: 8];
          if (uh_b) vq_used_q[gq][32 + b*8 +: 8] <= wdata_i[b*8 +: 8];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_vqn
      if (!rst_ni) begin
        vq_num_q[gq]    <= 16'h0;
        vq_num_ok_q[gq] <= 1'b0;
        vq_ready_q[gq]  <= 1'b0;
      end else if (dev_rst_gq) begin
        vq_num_q[gq]    <= 16'h0;
        vq_num_ok_q[gq] <= 1'b0;
        vq_ready_q[gq]  <= 1'b0;
      end else begin
        if (q_qrst) begin
          vq_num_q[gq]    <= 16'h0;
          vq_num_ok_q[gq] <= 1'b0;
        end else if (q_num_wr) begin
          vq_num_q[gq]    <= wdata_i[15:0];
          vq_num_ok_q[gq] <= 1'b1;
        end
        if (q_stop) begin
          vq_ready_q[gq] <= 1'b0;
        end else if (q_rdy_set) begin
          vq_ready_q[gq] <= 1'b1;
        end
      end
    end
  end

  // H-PT1 split: selectors vs `driver_features_q` (64b byte-sliced!) vs `features_ok_q`!
  wire dev_rst_sel = req_write && addr_hi0 && (addr_i[7:0] == 8'h70) && wdata_is_0;
  wire dev_rst_df  = req_write && addr_hi0 && (addr_i[7:0] == 8'h70) && wdata_is_0;
  wire dev_rst_st  = req_write && addr_hi0 && (addr_i[7:0] == 8'h70) && wdata_is_0;
  wire df_sel_is0  = (driver_features_sel_q[15:0] == 16'h0) && (driver_features_sel_q[31:16] == 16'h0);
  wire df_sel_is1  = (driver_features_sel_q[15:0] == 16'd1) && (driver_features_sel_q[31:16] == 16'h0);
  wire df_wr_en    = valid_wr && addr_hi0 && (addr_i[7:0] == 8'h20);
  wire df_wr_lo    = df_wr_en && df_sel_is0;
  wire df_wr_hi    = df_wr_en && df_sel_is1;

  for (genvar b = 0; b < 4; b++) begin : gen_df_b
    logic dr_b, wl_b, wh_b;
    assign dr_b = dev_rst_df;
    assign wl_b = df_wr_lo;
    assign wh_b = df_wr_hi;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_df_b
      if (!rst_ni)    begin driver_features_q[b*8 +: 8] <= 8'h0; driver_features_q[32 + b*8 +: 8] <= 8'h0; end
      else if (dr_b)  begin driver_features_q[b*8 +: 8] <= 8'h0; driver_features_q[32 + b*8 +: 8] <= 8'h0; end
      else begin
        if (wl_b) driver_features_q[b*8 +: 8]      <= wdata_i[b*8 +: 8];
        if (wh_b) driver_features_q[32 + b*8 +: 8] <= wdata_i[b*8 +: 8];
      end
    end
  end

  wire wr_dev_fsel = valid_wr && addr_hi0 && (addr_i[7:0] == 8'h14);
  wire wr_drv_fsel = valid_wr && addr_hi0 && (addr_i[7:0] == 8'h24);
  wire wr_qsel     = valid_wr && addr_hi0 && (addr_i[7:0] == 8'h30);

  for (genvar b = 0; b < 4; b++) begin : gen_sel32_b
    logic rs_b, w1_b, w2_b, w3_b;
    assign rs_b = dev_rst_sel;
    assign w1_b = wr_dev_fsel;
    assign w2_b = wr_drv_fsel;
    assign w3_b = wr_qsel;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sel_b
      if (!rst_ni)   begin device_features_sel_q[b*8 +: 8] <= 8'h0; driver_features_sel_q[b*8 +: 8] <= 8'h0; queue_sel_q[b*8 +: 8] <= 8'h0; end
      else if (rs_b) begin device_features_sel_q[b*8 +: 8] <= 8'h0; driver_features_sel_q[b*8 +: 8] <= 8'h0; queue_sel_q[b*8 +: 8] <= 8'h0; end
      else begin
        if (w1_b) device_features_sel_q[b*8 +: 8] <= wdata_i[b*8 +: 8];
        if (w2_b) driver_features_sel_q[b*8 +: 8] <= wdata_i[b*8 +: 8];
        if (w3_b) queue_sel_q[b*8 +: 8]           <= wdata_i[b*8 +: 8];
      end
    end
  end

  wire fok_w_lo_ok = (((wdata_i[15:0]  & ~DeviceFeatures[15:0])  == 16'h0) &&
                      ((wdata_i[31:16] & ~DeviceFeatures[31:16]) == 16'h0));
  wire fok_w_hi_ok = (((wdata_i[15:0]  & ~DeviceFeatures[47:32]) == 16'h0) &&
                      ((wdata_i[31:16] & ~DeviceFeatures[63:48]) == 16'h0));
  wire fok_q_lo_ok = (((driver_features_q[15:0]  & ~DeviceFeatures[15:0])  == 16'h0) &&
                      ((driver_features_q[31:16] & ~DeviceFeatures[31:16]) == 16'h0));
  wire fok_q_hi_ok = (((driver_features_q[47:32] & ~DeviceFeatures[47:32]) == 16'h0) &&
                      ((driver_features_q[63:48] & ~DeviceFeatures[63:48]) == 16'h0));

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fok
    if (!rst_ni)          features_ok_q <= 1'b0;
    else if (dev_rst_sel) features_ok_q <= 1'b0;
    else if (df_wr_lo)    features_ok_q <= fok_w_lo_ok && fok_q_hi_ok && driver_features_q[32];
    else if (df_wr_hi)    features_ok_q <= fok_q_lo_ok && fok_w_hi_ok && wdata_i[0];
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_status_irq
    if (!rst_ni) begin
      notify_pending_q      <= '0;
      queue_reset_pending_q <= '0;
      status_q              <= '0;
      needs_reset_q         <= 1'b0;
      irq_status_q          <= '0;
      link_up_q             <= 1'b0;
      link_init_q           <= 1'b0;
    end else if (dev_rst_st) begin
      notify_pending_q      <= '0;
      queue_reset_pending_q <= '0;
      status_q              <= '0;
      needs_reset_q         <= 1'b0;
      irq_status_q          <= '0;
      link_up_q             <= link_up_i;
      link_init_q           <= 1'b1;
    end else begin
      if (valid_wr && addr_hi0 && (addr_i[7:0] == 8'h70)) status_q <= status_next;
      if (invalid_access) needs_reset_q <= 1'b1;
      notify_pending_q <= (notify_pending_q & ~notify_clear_i) | notify_set;
      irq_status_q     <= (irq_status_q & ~irq_ack) | irq_set;
      link_up_q        <= link_up_i;
      link_init_q      <= 1'b1;
    end
  end

  wire cfg_gen_inc = !dev_rst_st && (config_event_i || link_chg_ev);
  wire [16:0] cgen_lo = {1'b0, cfg_generation_q[15:0]} + 17'd1;
  wire [15:0] cgen_hi = cfg_generation_q[31:16] + 16'(cgen_lo[16]);
  for (genvar b = 0; b < 4; b++) begin : gen_cgen_b
    logic cg_b;
    assign cg_b = cfg_gen_inc;
    wire [31:0] cgen_nxt = {cgen_hi, cgen_lo[15:0]};
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cg_b
      if (!rst_ni)   cfg_generation_q[b*8 +: 8] <= 8'h0;
      else if (cg_b) cfg_generation_q[b*8 +: 8] <= cgen_nxt[b*8 +: 8];
    end
  end

  logic unused_testmode;
  assign unused_testmode = testmode_i;

endmodule
