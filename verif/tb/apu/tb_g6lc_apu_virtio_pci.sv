// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// tb_g6lc_apu_virtio_pci — directed bench for the W9 VirtIO 1.2 Modern
// PCIe Type-0 transport + display scanout bridge (g6lc_apu_virtio_pci).
// Drives the 256-byte PCIe config space and the 16 KiB BAR4 window split
// into the four virtio capability regions (common_cfg / notify / isr /
// device_cfg), negotiates VIRTIO_F_VERSION_1 + the virtio-gpu feature set,
// programs both virtqueues, exercises the doorbell/used-buffer INTx and
// MSI-X interrupt paths, the scanout telemetry bridge and the VirtIO 1.2
// device-reset handshake, plus the Enable=0 tie-off.
//
// Both cfg_* and bar_* are synchronous 1-cycle-latency read/write ports:
// a request driven at a negedge is captured at the next posedge and the
// registered rvalid/rdata are stable at the following negedge.  The read
// tasks deposit the captured dword into the shared `rd_data` scratch.

`timescale 1ns/1ps

module tb_g6lc_apu_virtio_pci;

  import g6lc_apu_pkg::*;
  import g6lc_apu_vg_pkg::*;

  // ------------------------------------------------------------------
  // clock / reset
  // ------------------------------------------------------------------
  logic clk;
  logic rst_n;
  always #5 clk = ~clk;

  // ------------------------------------------------------------------
  // DUT signals
  // ------------------------------------------------------------------
  logic        cfg_req_i, cfg_we_i;
  logic [7:0]  cfg_addr_i;
  logic [31:0] cfg_wdata_i;
  logic [3:0]  cfg_wstrb_i;
  logic [31:0] cfg_rdata_o;
  logic        cfg_rvalid_o;

  logic        bar_req_i, bar_we_i;
  logic [13:0] bar_addr_i;
  logic [31:0] bar_wdata_i;
  logic [3:0]  bar_wstrb_i;
  logic [31:0] bar_rdata_o;
  logic        bar_rvalid_o;

  apu_vq_state_t        vq_state_o [2];
  logic [1:0]           queue_enable_o;
  logic [1:0]           notify_pending_o;
  logic [1:0]           notify_clear_i;
  logic                 reset_req_o;
  logic                 reset_done_i;
  logic                 used_valid_i;
  logic [15:0]          used_qid_i;
  apu_vg_scanout_t      scanout_i;
  logic                 scanout_flush_i;
  logic                 irq_o, msix_req_o;
  logic [15:0]          msix_vec_o;

  // Enable=1 DUT
  g6lc_apu_virtio_pci #(
    .Enable(1'b1), .NumQueues(2), .QueueMaxSize(256),
    .NumScanouts(1), .NumCapsets(2)
  ) dut (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .cfg_req_i(cfg_req_i), .cfg_we_i(cfg_we_i), .cfg_addr_i(cfg_addr_i),
    .cfg_wdata_i(cfg_wdata_i), .cfg_wstrb_i(cfg_wstrb_i),
    .cfg_rdata_o(cfg_rdata_o), .cfg_rvalid_o(cfg_rvalid_o),
    .bar_req_i(bar_req_i), .bar_we_i(bar_we_i), .bar_addr_i(bar_addr_i),
    .bar_wdata_i(bar_wdata_i), .bar_wstrb_i(bar_wstrb_i),
    .bar_rdata_o(bar_rdata_o), .bar_rvalid_o(bar_rvalid_o),
    .vq_state_o(vq_state_o), .queue_enable_o(queue_enable_o),
    .notify_pending_o(notify_pending_o), .notify_clear_i(notify_clear_i),
    .reset_req_o(reset_req_o), .reset_done_i(reset_done_i),
    .used_valid_i(used_valid_i), .used_qid_i(used_qid_i),
    .scanout_i(scanout_i), .scanout_flush_i(scanout_flush_i),
    .irq_o(irq_o), .msix_req_o(msix_req_o), .msix_vec_o(msix_vec_o)
  );

  // Enable=0 tie-off DUT (case 6)
  logic        e0_cfg_rvalid, e0_bar_rvalid, e0_irq, e0_msix_req, e0_reset_req;
  logic [31:0] e0_cfg_rdata, e0_bar_rdata;
  logic [1:0]  e0_qen, e0_npend, e0_nclr;
  logic        e0_usedv, e0_rdone, e0_flush;
  logic [15:0] e0_usedqid, e0_msixvec;
  apu_vg_scanout_t e0_scan;
  g6lc_apu_virtio_pci #(.Enable(1'b0), .NumQueues(2)) dut0 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .cfg_req_i(1'b0), .cfg_we_i(1'b0), .cfg_addr_i(8'h0),
    .cfg_wdata_i(32'h0), .cfg_wstrb_i(4'h0),
    .cfg_rdata_o(e0_cfg_rdata), .cfg_rvalid_o(e0_cfg_rvalid),
    .bar_req_i(1'b0), .bar_we_i(1'b0), .bar_addr_i(14'h0),
    .bar_wdata_i(32'h0), .bar_wstrb_i(4'h0),
    .bar_rdata_o(e0_bar_rdata), .bar_rvalid_o(e0_bar_rvalid),
    .vq_state_o(), .queue_enable_o(e0_qen), .notify_pending_o(e0_npend),
    .notify_clear_i(e0_nclr), .reset_req_o(e0_reset_req),
    .reset_done_i(e0_rdone), .used_valid_i(e0_usedv), .used_qid_i(e0_usedqid),
    .scanout_i(e0_scan), .scanout_flush_i(e0_flush),
    .irq_o(e0_irq), .msix_req_o(e0_msix_req), .msix_vec_o(e0_msixvec)
  );

  // ------------------------------------------------------------------
  // check accounting + irq/msix monitors + read-data scratch
  // ------------------------------------------------------------------
  int unsigned checks = 0, errors = 0;
  logic        irq_seen, msix_seen;
  logic [15:0] msix_vec_seen;
  logic [31:0] rd_data;
  always @(negedge clk) begin
    // blocking assigns: TB-only observability latches, written solely here
    // (the initial block never writes them) to avoid cross-process races.
    if (irq_o)      irq_seen     = 1'b1;
    if (msix_req_o) begin
      msix_seen     = 1'b1;
      msix_vec_seen = msix_vec_o;
    end
  end

  task automatic chk(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("  FAIL: %s", msg);
    end
  endtask

  // ------------------------------------------------------------------
  // bus tasks — 1-cycle registered read/write; reads deposit rd_data
  // ------------------------------------------------------------------
  task automatic cfg_rd(input logic [7:0] a);
    @(negedge clk);
    cfg_req_i <= 1'b1; cfg_we_i <= 1'b0; cfg_addr_i <= a;
    cfg_wdata_i <= 32'h0; cfg_wstrb_i <= 4'h0;
    @(posedge clk);
    @(negedge clk);
    rd_data = cfg_rdata_o;
    cfg_req_i <= 1'b0;
    @(posedge clk); @(negedge clk);
  endtask

  task automatic cfg_wr(input logic [7:0] a, input logic [31:0] d,
                        input logic [3:0] s = 4'hF);
    @(negedge clk);
    cfg_req_i <= 1'b1; cfg_we_i <= 1'b1; cfg_addr_i <= a;
    cfg_wdata_i <= d; cfg_wstrb_i <= s;
    @(posedge clk);
    @(negedge clk);
    cfg_req_i <= 1'b0;
    @(posedge clk); @(negedge clk);
  endtask

  task automatic bar_rd(input logic [13:0] a);
    @(negedge clk);
    bar_req_i <= 1'b1; bar_we_i <= 1'b0; bar_addr_i <= a;
    bar_wdata_i <= 32'h0; bar_wstrb_i <= 4'h0;
    @(posedge clk);
    @(negedge clk);
    rd_data = bar_rdata_o;
    bar_req_i <= 1'b0;
    @(posedge clk); @(negedge clk);
  endtask

  task automatic bar_wr(input logic [13:0] a, input logic [31:0] d,
                        input logic [3:0] s = 4'hF);
    @(negedge clk);
    bar_req_i <= 1'b1; bar_we_i <= 1'b1; bar_addr_i <= a;
    bar_wdata_i <= d; bar_wstrb_i <= s;
    @(posedge clk);
    @(negedge clk);
    bar_req_i <= 1'b0;
    @(posedge clk); @(negedge clk);
  endtask

  // common_cfg helpers (BAR4 region 0)
  task automatic cmn_rd(input logic [7:0] off);
    bar_rd({6'h0, off});
  endtask
  task automatic cmn_wr(input logic [7:0] off, input logic [31:0] d,
                        input logic [3:0] s = 4'hF);
    bar_wr({6'h0, off}, d, s);
  endtask
  // device_status write (common offset 0x14, byte0)
  task automatic dev_status_wr(input logic [7:0] st);
    cmn_wr(8'h14, {24'h0, st}, 4'h1);
  endtask
  // queue_select write (common offset 0x14, bytes2-3 -> wdata[31:16])
  task automatic queue_sel_wr(input logic [15:0] q);
    cmn_wr(8'h14, {q, 16'h0}, 4'hC);
  endtask

  // ------------------------------------------------------------------
  // test
  // ------------------------------------------------------------------
  initial begin
    // init
    cfg_req_i<=0; cfg_we_i<=0; cfg_addr_i<=0; cfg_wdata_i<=0; cfg_wstrb_i<=0;
    bar_req_i<=0; bar_we_i<=0; bar_addr_i<=0; bar_wdata_i<=0; bar_wstrb_i<=0;
    notify_clear_i<=0; reset_done_i<=0; used_valid_i<=0; used_qid_i<=0;
    scanout_flush_i<=0;
    scanout_i <= '0;
    e0_scan    <= '0;
    rd_data    <= 0;
    rst_n = 0;
    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (4) @(posedge clk);
    irq_seen<=0; msix_seen<=0; msix_vec_seen<=0;

    // ================================================================
    // CASE 1 — PCIe enumeration & capability walk
    // ================================================================
    $display("CASE1 pci enum + cap walk");
    cfg_rd(8'h00); chk(rd_data == 32'h1050_1AF4, "cfg[0x00] VID/DID virtio-gpu");
    cfg_rd(8'h04); chk(((rd_data >> 16) & 16'h0010) != 0, "cfg[0x04] CapList bit4");
    cfg_rd(8'h08); chk(rd_data == 32'h0380_0001, "cfg[0x08] class 0x038000 rev1");
    cfg_rd(8'h0C); chk(rd_data == 32'h0000_0000, "cfg[0x0C] header type 0");
    cfg_rd(8'h34); chk(rd_data == 32'h0000_0040, "cfg[0x34] cap ptr ->0x40");
    cfg_rd(8'h3C); chk(rd_data == 32'h0000_0100, "cfg[0x3C] int pin INTA");
    // BAR4 sizing probe: write all-ones -> read mask|type
    cfg_wr(8'h20, 32'hFFFF_FFFF, 4'hF);
    cfg_rd(8'h20); chk(rd_data == 32'hFFFF_C00C, "BAR4 probe 0xFFFF_C00C");
    // program a real 16 KiB-aligned base
    cfg_wr(8'h20, 32'hF000_0000, 4'hF);
    cfg_rd(8'h20); chk(rd_data == 32'hF000_000C, "BAR4 base|type 0xF000000C");
    cfg_rd(8'h24); chk(rd_data == 32'h0000_0000, "BAR4 hi dword");
    // capability list walk: COMMON/NOTIFY/ISR/DEVICE/MSI-X(next=0)
    cfg_rd(8'h40); chk(rd_data == 32'h01_10_50_09, "cap@0x40 COMMON cfg");
    cfg_rd(8'h50); chk(rd_data == 32'h02_14_64_09, "cap@0x50 NOTIFY cfg");
    cfg_rd(8'h64); chk(rd_data == 32'h03_10_74_09, "cap@0x64 ISR cfg");
    cfg_rd(8'h74); chk(rd_data == 32'h04_10_84_09, "cap@0x74 DEVICE cfg");
    cfg_rd(8'h84); chk((rd_data & 8'hFF) == 8'h11, "cap@0x84 MSI-X cap_id");
    cfg_rd(8'h84); chk(((rd_data >> 8) & 8'hFF) == 8'h00, "cap@0x84 next=0 end");

    // ================================================================
    // CASE 2 — feature negotiation + queue programming (both queues)
    // ================================================================
    $display("CASE2 features + queue programming");
    cmn_wr(8'h00, 32'h0, 4'hF);                 // device_feature_select=0
    cmn_rd(8'h04); chk(rd_data == 32'h0000_003F, "dev_feat sel0 = 0x3F");
    cmn_wr(8'h00, 32'h1, 4'hF);                 // device_feature_select=1
    cmn_rd(8'h04); chk(rd_data == 32'h0000_0001, "dev_feat sel1 = VERSION_1");
    // driver_feature: sel0=GPU feats, sel1=VERSION_1
    cmn_wr(8'h08, 32'h0, 4'hF);                 // driver_feature_select=0
    cmn_wr(8'h0C, 32'h0000_003F, 4'hF);         // driver_feature = GPU feats
    cmn_wr(8'h08, 32'h1, 4'hF);                 // driver_feature_select=1
    cmn_wr(8'h0C, 32'h0000_0001, 4'hF);         // driver_feature = VERSION_1
    // status: ACK -> DRIVER -> FEATURES_OK -> DRIVER_OK
    dev_status_wr(8'h01);
    cmn_rd(8'h14); chk((rd_data & 8'hFF) == 8'h01, "status ACK");
    dev_status_wr(8'h03);
    cmn_rd(8'h14); chk((rd_data & 8'hFF) == 8'h03, "status DRIVER");
    dev_status_wr(8'h0B);                        // +FEATURES_OK
    cmn_rd(8'h14); chk((rd_data & 8'hFF) == 8'h0B, "status FEATURES_OK");
    dev_status_wr(8'h0F);                        // +DRIVER_OK
    cmn_rd(8'h14); chk((rd_data & 8'hFF) == 8'h0F, "status DRIVER_OK");
    // queue 0: select, program desc/avail/used/size/enable
    queue_sel_wr(16'h0);
    cmn_wr(8'h20, 32'h0000_1000, 4'hF);         // queue_desc lo
    cmn_wr(8'h24, 32'h0000_0000, 4'hF);         // queue_desc hi
    cmn_wr(8'h28, 32'h0000_2000, 4'hF);         // queue_driver(avail) lo
    cmn_wr(8'h2C, 32'h0000_0000, 4'hF);         // avail hi
    cmn_wr(8'h30, 32'h0000_3000, 4'hF);         // queue_device(used) lo
    cmn_wr(8'h34, 32'h0000_0000, 4'hF);         // used hi
    cmn_wr(8'h18, 32'h0000_0100, 4'h3);         // queue_size=256 (low half)
    cmn_wr(8'h1C, 32'h0000_0001, 4'h1);         // queue_enable=1 (low byte)
    // queue 1
    queue_sel_wr(16'h1);
    cmn_wr(8'h20, 32'h0000_5000, 4'hF);
    cmn_wr(8'h24, 32'h0000_0000, 4'hF);
    cmn_wr(8'h28, 32'h0000_6000, 4'hF);
    cmn_wr(8'h2C, 32'h0000_0000, 4'hF);
    cmn_wr(8'h30, 32'h0000_7000, 4'hF);
    cmn_wr(8'h34, 32'h0000_0000, 4'hF);
    cmn_wr(8'h18, 32'h0000_0080, 4'h3);         // queue_size=128
    cmn_wr(8'h1C, 32'h0000_0001, 4'h1);         // queue_enable=1
    repeat (2) @(posedge clk);
    // verify vq_state_o + queue_enable_o
    chk(vq_state_o[0].desc == 64'h0000_0000_0000_1000, "vq0.desc");
    chk(vq_state_o[0].avail== 64'h0000_0000_0000_2000, "vq0.avail");
    chk(vq_state_o[0].used == 64'h0000_0000_0000_3000, "vq0.used");
    chk(vq_state_o[0].num  == 16'h0100, "vq0.num=256");
    chk(vq_state_o[0].ready== 1'b1, "vq0.ready");
    chk(vq_state_o[1].desc == 64'h0000_0000_0000_5000, "vq1.desc");
    chk(vq_state_o[1].avail== 64'h0000_0000_0000_6000, "vq1.avail");
    chk(vq_state_o[1].used == 64'h0000_0000_0000_7000, "vq1.used");
    chk(vq_state_o[1].num  == 16'h0080, "vq1.num=128");
    chk(queue_enable_o == 2'b11, "queue_enable_o[1:0]=11");

    // ================================================================
    // CASE 3 — doorbell notify + INTx & MSI-X interrupts
    // ================================================================
    $display("CASE3 notify + INTx + MSI-X");
    // notify queue0 via BAR4 notify region (offset 0x1000 + 4*0)
    bar_wr(14'h1000, 32'h0000_0000, 4'hF);
    repeat (2) @(posedge clk);
    chk(notify_pending_o[0] == 1'b1, "notify_pending_o[0] after doorbell q0");
    chk(notify_pending_o[1] == 1'b0, "notify_pending_o[1] idle");
    notify_clear_i <= 2'b01;                       // backend clears q0
    repeat (2) @(posedge clk);
    notify_clear_i <= 2'b00;
    repeat (2) @(posedge clk);
    chk(notify_pending_o[0] == 1'b0, "notify_pending_o[0] cleared");
    // notify queue1 via offset 0x1004
    bar_wr(14'h1004, 32'h0000_0001, 4'hF);
    repeat (2) @(posedge clk);
    chk(notify_pending_o[1] == 1'b1, "notify_pending_o[1] after doorbell q1");
    notify_clear_i <= 2'b10;
    repeat (2) @(posedge clk);
    notify_clear_i <= 2'b00;
    // used-buffer -> INTx (msix still disabled); deassert on negedge so the
    // pulse is stable-high across the whole posedge (avoids an NBA race
    // between the input deassert and always_ff sampling the event decode).
    used_valid_i <= 1'b1; used_qid_i <= 16'h0;
    @(posedge clk);
    @(negedge clk);
    used_valid_i <= 1'b0;
    repeat (4) @(posedge clk);
    chk(irq_seen == 1'b1, "irq_o (INTx) seen on used_valid q0");
    // read ISR (bar 0x2000) -> isr bit0, read-and-clear drops irq_o
    begin
      bar_rd(14'h2000);
      chk((rd_data & 32'h1) != 0, "ISR bit0 used-buffer set");
      repeat (3) @(posedge clk);
      chk(irq_o == 1'b0, "irq_o low after ISR read-and-clear");
    end
    // enable MSI-X via cfg cap @0x84 (msg_ctrl bit31 = MSI-X Enable)
    cfg_wr(8'h84, 32'h8000_0000, 4'hF);
    // program queue0 msix_vector = 1 (common dw6 high half, sel=q0)
    queue_sel_wr(16'h0);
    cmn_wr(8'h18, 32'h0001_0000, 4'hC);            // {vec=1} high half only
    // used_valid q0 -> MSI-X pulse vec=1, irq_o stays 0
    // (seen-flags are only written by the negedge monitor; msix_req_o cannot
    //  fire before MSI-X is enabled, so no mid-test clear is needed — and a
    //  blocking/NBA clear here would race the monitor's set.)
    used_valid_i <= 1'b1; used_qid_i <= 16'h0;
    @(posedge clk);
    @(negedge clk);
    used_valid_i <= 1'b0;
    repeat (4) @(posedge clk);
    chk(msix_seen == 1'b1, "msix_req_o pulse on used_valid q0");
    chk(msix_vec_seen == 16'h1, "msix_vec_o == queue_msix_vector 1");
    chk(irq_o == 1'b0, "irq_o==0 while MSI-X enabled");
    // drain ISR so isr_q doesn't leak into later cases
    begin bar_rd(14'h2000); end

    // ================================================================
    // CASE 4 — display scanout bridge & virtio_gpu_config
    // ================================================================
    $display("CASE4 scanout bridge");
    // device_cfg: num_scanouts / num_capsets / events_read
    bar_rd(14'h3008); chk(rd_data == 32'h0000_0001, "num_scanouts==1");
    bar_rd(14'h300C); chk(rd_data == 32'h0000_0002, "num_capsets==2");
    bar_rd(14'h3000); chk((rd_data & 32'h1) == 32'h0, "events_read clear init");
    // drive scanout telemetry + flush
    scanout_i <= '{
      enabled:1'b1, res_id:32'h7, base_addr:64'h0000_0040_0000_0000,
      stride:32'h1E00, width:16'd1920, height:16'd1080,
      rect_x:16'd0, rect_y:16'd0, format:8'h8, flush_seq:16'h1
    };
    @(posedge clk);
    // capture config_generation before/after flush
    begin
      logic [31:0] g0, g1, isr, ev;
      cmn_rd(8'h14); g0 = rd_data;                     // {sel,gen,status}
      scanout_flush_i <= 1'b1;
      @(posedge clk);
      @(negedge clk);
      scanout_flush_i <= 1'b0;
      repeat (3) @(posedge clk);
      cmn_rd(8'h14); g1 = rd_data;
      chk(((g1 >> 8) & 8'hFF) == (((g0 >> 8) & 8'hFF) + 8'd1),
          "config_generation incremented on scanout_flush");
      bar_rd(14'h3000); ev = rd_data;                  // events_read
      chk((ev & 32'h1) != 0, "events_read[0] DISPLAY set");
      bar_rd(14'h2000); isr = rd_data;                 // ISR read (clears)
      chk((isr & 32'h2) != 0, "ISR bit1 config-change set");
      // events_clear W1C
      bar_wr(14'h3004, 32'h0000_0001, 4'hF);
      repeat (2) @(posedge clk);
      bar_rd(14'h3000);
      chk((rd_data & 32'h1) == 32'h0, "events_clear W1C clears DISPLAY");
    end
    // live scanout telemetry mirrors scanout_i
    bar_rd(14'h3010); chk(rd_data == 32'h0000_0001, "telemetry enabled");
    bar_rd(14'h3014); chk(rd_data == 32'h0000_0007, "telemetry res_id==7");
    bar_rd(14'h3018); chk(rd_data == 32'h0000_0000, "telemetry base_addr lo");
    bar_rd(14'h301C); chk(rd_data == 32'h0000_0040, "telemetry base_addr hi");
    bar_rd(14'h3020); chk(rd_data == 32'h0000_1E00, "telemetry stride==7680");
    bar_rd(14'h3024); chk(rd_data == 32'h0438_0780, "telemetry {h=1080,w=1920}");
    bar_rd(14'h3028); chk(rd_data == 32'h0000_0000, "telemetry {rect_y,rect_x}");
    bar_rd(14'h302C); chk(rd_data == 32'h0008_0001, "telemetry {fmt=8,seq=1}");

    // ================================================================
    // CASE 5 — VirtIO 1.2 device reset handshake
    // ================================================================
    $display("CASE5 reset handshake");
    // device is live with queues enabled; write device_status=0 -> reset
    dev_status_wr(8'h00);
    repeat (2) @(posedge clk);
    chk(reset_req_o == 1'b1, "reset_req_o asserted on status=0");
    chk(queue_enable_o == 2'b00, "queue_enable_o dropped during reset");
    // backend acks
    reset_done_i <= 1'b1;
    repeat (2) @(posedge clk);
    reset_done_i <= 1'b0;
    repeat (3) @(posedge clk);
    chk(reset_req_o == 1'b0, "reset_req_o cleared after reset_done_i");
    cmn_rd(8'h14); chk((rd_data & 8'hFF) == 8'h00, "device_status reads 0 post-reset");
    chk(vq_state_o[0].desc == 64'h0, "vq0 cleared post-reset");
    chk(queue_enable_o == 2'b00, "queues stay disabled post-reset");

    // ================================================================
    // CASE 6 — Enable=0 tie-off
    // ================================================================
    $display("CASE6 Enable=0 tie-off");
    repeat (2) @(posedge clk);
    chk(e0_cfg_rdata == 32'h0 && e0_cfg_rvalid == 0, "E0 cfg outputs tied 0");
    chk(e0_bar_rdata == 32'h0 && e0_bar_rvalid == 0, "E0 bar outputs tied 0");
    chk(e0_irq == 0 && e0_msix_req == 0 && e0_msixvec == 16'h0, "E0 irq/msix tied 0");
    chk(e0_qen == 2'b00 && e0_npend == 2'b00, "E0 queue outs tied 0");
    chk(e0_reset_req == 0, "E0 reset_req tied 0");

    // ------------------------------------------------------------------
    if (errors == 0)
      $display("PASS tb_g6lc_apu_virtio_pci cases=6 checks=%0d", checks);
    else
      $display("FAIL tb_g6lc_apu_virtio_pci cases=6 checks=%0d errors=%0d",
               checks, errors);
    $finish;
  end

endmodule
