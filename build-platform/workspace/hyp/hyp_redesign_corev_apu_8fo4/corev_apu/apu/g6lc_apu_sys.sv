// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// SoC-facing APU wrapper: transport AXI-Lite plus the firmware mailbox.
// Memory alone, exec alone, or both under g6lc_apu_sched.
// g6lc_apu_axi_lite stays transport-only. Default-off.

// Interplay: guest AXI-Lite ==> VirtioMmio; mailbox <-> ApuMem XOR ExecCluster;
// VenusEn: notify ==> vgsys(vqwalk --> vgtop, apmem ==> AXI) ==> used/ISR.
// Private vgpu leaves --? this module. See AGENTS-impl-interplays.md.
// Timing impact: the Venus seam adds no combinational path — notify levels
// and used/reset/stop handshakes are registered in both directions
// (notify_pending_q/vqwalk clr_q, used_valid held, reset_done/idle FSMs).
module g6lc_apu_sys_mc
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter config_pkg::cva6_cfg_t CoreCfg = config_pkg::cva6_cfg_t'(0),
  // Venus ring ALIVE watchdog refresh period: 2**AliveTickLog2 cycles
  // (~1 ms at 1 GHz; sim fixtures override to 12)
  parameter int unsigned AliveTickLog2 = 20,
  // §7b exception contract: cmdexec per-work-item watchdog —
  // 2**WorkBudgetLog2 cycles without issue/completion progress while
  // work is outstanding is device loss (~1 s at 1 GHz; fixtures
  // override)
  parameter int unsigned WorkBudgetLog2 = 30,
  parameter type axi_req_t = apu_axi_req_t,
  parameter type axi_rsp_t = apu_axi_resp_t,
  parameter type dma_req_t = apu_dma_axi_req_t,
  parameter type dma_rsp_t = apu_dma_axi_resp_t,
  parameter int unsigned ExtDmaPorts = apu_eff_ext_dma_channels(ApuCfg)
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  axi_req_t guest_req_i,
  output axi_rsp_t guest_rsp_o,
  input  axi_req_t control_req_i,
  output axi_rsp_t control_rsp_o,
  input  logic control_aw_authorized_i,
  input  logic control_ar_authorized_i,
  output logic guest_irq_o,
  output logic control_irq_o,
  output apu_vq_state_t vq_state_o [APU_NUM_QUEUES],
  output logic [APU_NUM_QUEUES-1:0] queue_enable_o,
  output logic backend_reset_req_o,
  output logic [APU_NUM_QUEUES-1:0] backend_queue_stop_req_o,
  input  logic backend_reset_done_i,
  input  logic [APU_NUM_QUEUES-1:0] backend_idle_i,
  input  logic used_valid_i,
  input  logic [31:0] used_qid_i,
  input  logic [31:0] used_context_i,
  input  logic [63:0] used_fence_i,
  input  logic [31:0] used_len_i,
  output logic used_ready_o,
  input  logic cfg_display_event_i,
  output logic bus_fault_o,
  output dma_req_t dma_req_o [ExtDmaPorts-1:0],
  input  dma_rsp_t dma_rsp_i [ExtDmaPorts-1:0],
  input  logic guest_hold_i,
  input  logic [31:0] guest_epoch_i,
  input  logic ctrl_hold_i,
  input  logic [31:0] ctrl_epoch_i,
  output logic [31:0] epoch_o,
  // §display scanout: flat view of the Venus scanout descriptor +
  // RESOURCE_FLUSH pulse for the QEMU bridge (RTL -> bridge layer).
  // g6lc_apu_sys stays free of g6lc_apu_vg_pkg — Flist.apu_mem compiles
  // it without the Venus package — so gen_venus flattens i_vgsys'
  // apu_vg_scanout_t through the layout-identical apu_scanout_flat_t
  // mirror declared below.
  output logic        scanout_enabled_o,
  output logic [31:0] scanout_res_id_o,
  output logic [63:0] scanout_base_addr_o,
  output logic [31:0] scanout_stride_o,
  output logic [15:0] scanout_width_o,
  output logic [15:0] scanout_height_o,
  output logic [7:0]  scanout_format_o,
  output logic [15:0] scanout_flush_seq_o,
  output logic        scanout_flush_o
);
  localparam bit VenusEn = ApuCfg.Enable && ApuCfg.VenusEn;
  localparam bit MemEn = ApuCfg.Enable &&
      (ApuCfg.MaxResources != 0 || ApuCfg.MaxCmdBytes != 0 ||
       ApuCfg.SgEn || ApuCfg.DmaReadEn || ApuCfg.DmaWriteEn);
  localparam bit ExecWant = ApuCfg.Enable && ApuCfg.ExecEn;

  // Packed mirror of g6lc_apu_vg_pkg::apu_vg_scanout_t. Flist.apu_mem
  // compiles this module WITHOUT g6lc_apu_vg_pkg, so the Venus scanout
  // descriptor reaches the flat scanout_*_o ports through this
  // layout-identical packed struct — packed-struct port connections are
  // bit-compatible across identical member order/widths (checked under
  // lint and slang synthesis). Keep member order and widths in lockstep
  // with apu_vg_scanout_t in g6lc_apu_vg_pkg.sv.
  typedef struct packed {
    logic        enabled;
    logic [31:0] res_id;
    logic [63:0] base_addr;
    logic [31:0] stride;
    logic [15:0] width;
    logic [15:0] height;
    logic [15:0] rect_x;
    logic [15:0] rect_y;
    logic [7:0]  format;
    logic [15:0] flush_seq;
  } apu_scanout_flat_t;

  apu_reg_req_t mbox_req;
  apu_reg_rsp_t mbox_rsp;
  logic svc_idle, reset_req, lite_irq;
  logic [APU_NUM_QUEUES-1:0] stop_req;
  // backend seam wires: Venus drives them from vgsys, the firmware
  // branches pass the sys-level used_*/backend_* ports through and tie
  // the rest
  logic [APU_NUM_QUEUES-1:0] be_notify_pend, be_notify_clr, be_stop_ack;
  logic be_reset_ack, be_reset_done;
  logic [APU_NUM_QUEUES-1:0] be_idle;
  logic be_used_v, be_used_rdy;
  logic [31:0] be_used_qid, be_used_ctx, be_used_len;
  logic [63:0] be_used_fence;
  logic unused_be_np;
  assign unused_be_np = |be_notify_pend;

  assign backend_reset_req_o = reset_req;
  assign backend_queue_stop_req_o = stop_req;
  assign control_irq_o = lite_irq || bus_fault_o;

  `ifndef SYNTHESIS
  initial begin
    assert (apu_mem_exec_split(ApuCfg))
      else $fatal(1, "APU sys: memory and exec are not a legal pair");
  end
  `endif

  g6lc_apu_axi_lite #(
    .ApuCfg(ApuCfg), .CoreCfg(CoreCfg), .axi_req_t(axi_req_t), .axi_rsp_t(axi_rsp_t)
  ) i_lite (
    .clk_i, .rst_ni, .testmode_i,
    .guest_req_i, .guest_rsp_o, .control_req_i, .control_rsp_o,
    .control_aw_authorized_i, .control_ar_authorized_i,
    .guest_irq_o, .control_irq_o(lite_irq), .vq_state_o, .queue_enable_o,
    .backend_reset_req_o(reset_req), .backend_queue_stop_req_o(stop_req),
    .backend_reset_done_i(be_reset_done),
    .backend_idle_i(be_idle & {APU_NUM_QUEUES{svc_idle}}),
    .used_valid_i(be_used_v), .used_qid_i(be_used_qid),
    .used_context_i(be_used_ctx), .used_fence_i(be_used_fence),
    .used_len_i(be_used_len), .used_ready_o(be_used_rdy),
    .cfg_display_event_i, .mbox_req_o(mbox_req), .mbox_rsp_i(mbox_rsp),
    .guest_hold_i, .guest_epoch_i, .ctrl_hold_i, .ctrl_epoch_i, .epoch_o,
    .be_notify_pending_o(be_notify_pend), .be_notify_clear_i(be_notify_clr),
    .be_reset_ack_i(be_reset_ack), .be_queue_stop_ack_i(be_stop_ack)
  );

  if (VenusEn) begin : gen_venus
    // §6c F1: the generated-Venus hardware backend behind the virtio-mmio
    // seam — real split-virtqueue walking on guest memory, the aperture
    // exposed as SHM id 1. No firmware, no mailbox, no external work sink.
    logic [APU_NUM_QUEUES-1:0] vg_notify_clr;
    logic                    vg_reset_done, vg_idle;
    // §display: i_vgsys' packed scanout descriptor, flattened to the
    // scanout_*_o ports below (rect_x/rect_y stay internal to Venus).
    /* verilator lint_off UNUSEDSIGNAL */
    apu_scanout_flat_t       vg_scanout;
    /* verilator lint_on UNUSEDSIGNAL */
    // Seam-3/3b: vgsys exposes one AXI master per memory channel; this
    // module's dma_req_o/dma_rsp_i signature stays single-channel, so
    // MemChannels==2/4 merge the streams through tdma joins (2:1, or a
    // 2-level tree for 4).
    localparam int unsigned MemCh = apu_eff_mem_channels(ApuCfg);
    apu_dma_axi_req_t  vg_raw_req [MemCh-1:0];
    apu_dma_axi_resp_t vg_raw_rsp [MemCh-1:0];
    dma_req_t          vg_dma_req [MemCh-1:0];
    dma_rsp_t          vg_dma_rsp [MemCh-1:0];

    g6lc_apu_vgsys #(
      .Enable(1'b1), .WorkSink(1'b0), .ApuCfg(ApuCfg),
      .AliveTickLog2(AliveTickLog2), .WorkBudgetLog2(WorkBudgetLog2),
      // FP3/RP5/TP5 throughput knobs — the apu_eff_* helpers map a 0
      // cfg field onto the legacy default, so every pre-existing preset
      // elaborates to the identical single-issue shape it had before.
      .ShaderCores(apu_eff_shader_cores(ApuCfg)),
      .ShaderLanes(apu_eff_shader_lanes(ApuCfg)),
      .MaxWaves(apu_eff_max_waves(ApuCfg)),
      .VtxCacheEntries(ApuCfg.VtxCacheEntries),
      .TileBufEn(ApuCfg.TileBufEn),
      .TessGsEn(ApuCfg.TessGsEn),
      .ClearBurstBeats(apu_eff_clear_burst(ApuCfg)),
      .ScanQuadsPerClk(apu_eff_scan_quads(ApuCfg)),
      .InterpFmaLanes(apu_eff_interp_fma_lanes(ApuCfg)),
      .RopFastEn(ApuCfg.RopFastEn),
      .InterpPipeEn(apu_eff_interp_pipe_en(ApuCfg)),
      .RopWcEn(apu_eff_rop_wc_en(ApuCfg)),
      .VtxBurstEn(apu_eff_vtx_burst_en(ApuCfg)),
      .RastPipes(apu_eff_rast_pipes(ApuCfg)),
      .MemOutstPerPort(apu_eff_mem_outst(ApuCfg)),
      .MemChannels(MemCh)
    ) i_vgsys (
      .clk_i, .rst_ni, .testmode_i,
      .vq0_i(vq_state_o[0]), .vq1_i(vq_state_o[1]),
      .queue_enable_i(queue_enable_o),
      .notify_i(be_notify_pend), .notify_clear_o(vg_notify_clr),
      .used_valid_o(be_used_v), .used_qid_o(be_used_qid),
      .used_len_o(be_used_len), .used_ready_i(be_used_rdy),
      .last_avail_o(),
      .reset_req_i(reset_req), .reset_done_o(vg_reset_done),
      .idle_o(vg_idle), .bus_fault_o(bus_fault_o),
      .dma_req_o(vg_raw_req), .dma_rsp_i(vg_raw_rsp),
      .guest_base_i(ApuCfg.DmaWindowBase),
      .guest_bytes_i(ApuCfg.DmaWindowBytes),
      .ap_base_i(APU_SHM_BASE), .ap_bytes_i(APU_SHM_BYTES),
      .fault_cnt_o(),
      .work_valid_o(), .work_ready_i(1'b0), .work_o(),
      .work_done_i(1'b0), .work_done_pl_i('0),
      .done_o(), .fence_pulse_o(), .fence_id_o(), .fence_ring_o(),
      .ring_active_o(), .ring_status_o(), .ring_head_o(),
      .ring_extra_w_o(), .objtab_live_o(),
      .dbg_ot_valid_i(1'b0), .dbg_ot_ready_o(), .dbg_ot_req_i('0),
      .dbg_ot_cpl_valid_o(), .dbg_ot_cpl_ready_i(1'b0), .dbg_ot_cpl_o(),
      .scanout_o(vg_scanout), .scanout_flush_o(scanout_flush_o)
    );

    // Zero-FO4 field-by-field AXI4 master adapter between vgsys' fixed
    // apu_dma_axi_{req,resp}_t (IdW=4, UserW=64) and arbitrary SoC/hyp8
    // dma_{req,rsp}_t structs (e.g. g6lc_axi::req_t with IdW=4..6, UserW=1).
    localparam int unsigned OutIdW = $bits(vg_dma_req[0].aw.id);
    localparam int unsigned InIdW  = $bits(vg_raw_req[0].aw.id);
    for (genvar gch = 0; gch < MemCh; gch++) begin : g_vg_axi_adapt
      always_comb begin
        vg_dma_req[gch]          = '0;
        vg_dma_req[gch].aw.id    = OutIdW'(vg_raw_req[gch].aw.id);
        vg_dma_req[gch].aw.addr  = vg_raw_req[gch].aw.addr;
        vg_dma_req[gch].aw.len   = vg_raw_req[gch].aw.len;
        vg_dma_req[gch].aw.size  = vg_raw_req[gch].aw.size;
        vg_dma_req[gch].aw.burst = vg_raw_req[gch].aw.burst;
        vg_dma_req[gch].aw.lock  = vg_raw_req[gch].aw.lock;
        vg_dma_req[gch].aw.cache = vg_raw_req[gch].aw.cache;
        vg_dma_req[gch].aw.prot  = vg_raw_req[gch].aw.prot;
        vg_dma_req[gch].aw.qos   = vg_raw_req[gch].aw.qos;
        vg_dma_req[gch].aw.region= vg_raw_req[gch].aw.region;
        vg_dma_req[gch].aw.atop  = vg_raw_req[gch].aw.atop;
        vg_dma_req[gch].aw_valid = vg_raw_req[gch].aw_valid;
        vg_dma_req[gch].w.data   = vg_raw_req[gch].w.data;
        vg_dma_req[gch].w.strb   = vg_raw_req[gch].w.strb;
        vg_dma_req[gch].w.last   = vg_raw_req[gch].w.last;
        vg_dma_req[gch].w_valid  = vg_raw_req[gch].w_valid;
        vg_dma_req[gch].b_ready  = vg_raw_req[gch].b_ready;
        vg_dma_req[gch].ar.id    = OutIdW'(vg_raw_req[gch].ar.id);
        vg_dma_req[gch].ar.addr  = vg_raw_req[gch].ar.addr;
        vg_dma_req[gch].ar.len   = vg_raw_req[gch].ar.len;
        vg_dma_req[gch].ar.size  = vg_raw_req[gch].ar.size;
        vg_dma_req[gch].ar.burst = vg_raw_req[gch].ar.burst;
        vg_dma_req[gch].ar.lock  = vg_raw_req[gch].ar.lock;
        vg_dma_req[gch].ar.cache = vg_raw_req[gch].ar.cache;
        vg_dma_req[gch].ar.prot  = vg_raw_req[gch].ar.prot;
        vg_dma_req[gch].ar.qos   = vg_raw_req[gch].ar.qos;
        vg_dma_req[gch].ar.region= vg_raw_req[gch].ar.region;
        vg_dma_req[gch].ar_valid = vg_raw_req[gch].ar_valid;
        vg_dma_req[gch].r_ready  = vg_raw_req[gch].r_ready;

        vg_raw_rsp[gch]          = '0;
        vg_raw_rsp[gch].aw_ready = vg_dma_rsp[gch].aw_ready;
        vg_raw_rsp[gch].w_ready  = vg_dma_rsp[gch].w_ready;
        vg_raw_rsp[gch].b.id     = InIdW'(vg_dma_rsp[gch].b.id);
        vg_raw_rsp[gch].b.resp   = vg_dma_rsp[gch].b.resp;
        vg_raw_rsp[gch].b_valid  = vg_dma_rsp[gch].b_valid;
        vg_raw_rsp[gch].ar_ready = vg_dma_rsp[gch].ar_ready;
        vg_raw_rsp[gch].r.id     = InIdW'(vg_dma_rsp[gch].r.id);
        vg_raw_rsp[gch].r.data   = vg_dma_rsp[gch].r.data;
        vg_raw_rsp[gch].r.resp   = vg_dma_rsp[gch].r.resp;
        vg_raw_rsp[gch].r.last   = vg_dma_rsp[gch].r.last;
        vg_raw_rsp[gch].r_valid  = vg_dma_rsp[gch].r_valid;
      end
    end
    // Seam-3/3b channel merge onto the single sys DMA port: MemChannels==1
    // is a zero-cost wire; ==2 joins the two vgsys AXI masters through
    // the same transaction-locked 2:1 arbiter vgsys uses for xfer; ==4
    // cascades a 2-level binary tree of three 2:1 arbiters ((ch0,ch1)->
    // mid01, (ch2,ch3)->mid23, then (mid01,mid23)->dma_req_o) so the
    // top-level single dma_req_o/dma_rsp_i signature is unchanged.
    // Seam-3/3b + Cut-4 multi-channel external DMA mapping:
    // - ExtDmaPorts == MemCh (1:1, 2:2, 4:4): direct zero-arbitration wires
    // - ExtDmaPorts == 2 && MemCh == 4: two 2:1 tdma joins
    // - ExtDmaPorts == 1 && MemCh == 2/4: legacy 2:1 or 4:1 tdma merge
    if (ExtDmaPorts == MemCh) begin : g_vg_dma_direct
      for (genvar c = 0; c < ExtDmaPorts; c++) begin : g_ch
        assign dma_req_o[c]  = vg_dma_req[c];
        assign vg_dma_rsp[c] = dma_rsp_i[c];
      end
    end else if (ExtDmaPorts == 2 && MemCh == 4) begin : g_vg_dma_4to2
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma01 (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(vg_dma_req[0]), .a_rsp_o(vg_dma_rsp[0]),
        .b_req_i(vg_dma_req[1]), .b_rsp_o(vg_dma_rsp[1]),
        .mst_req_o(dma_req_o[0]), .mst_rsp_i(dma_rsp_i[0]));
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma23 (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(vg_dma_req[2]), .a_rsp_o(vg_dma_rsp[2]),
        .b_req_i(vg_dma_req[3]), .b_rsp_o(vg_dma_rsp[3]),
        .mst_req_o(dma_req_o[1]), .mst_rsp_i(dma_rsp_i[1]));
    end else if (MemCh == 2) begin : g_vg_dma2
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(vg_dma_req[0]), .a_rsp_o(vg_dma_rsp[0]),
        .b_req_i(vg_dma_req[1]), .b_rsp_o(vg_dma_rsp[1]),
        .mst_req_o(dma_req_o[0]), .mst_rsp_i(dma_rsp_i[0]));
      for (genvar c = 1; c < ExtDmaPorts; c++) begin : g_tie2
        assign dma_req_o[c] = '0;
      end
    end else begin : g_vg_dma4
      dma_req_t mid01_req, mid23_req;
      dma_rsp_t mid01_rsp, mid23_rsp;
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma01 (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(vg_dma_req[0]), .a_rsp_o(vg_dma_rsp[0]),
        .b_req_i(vg_dma_req[1]), .b_rsp_o(vg_dma_rsp[1]),
        .mst_req_o(mid01_req), .mst_rsp_i(mid01_rsp));
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma23 (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(vg_dma_req[2]), .a_rsp_o(vg_dma_rsp[2]),
        .b_req_i(vg_dma_req[3]), .b_rsp_o(vg_dma_rsp[3]),
        .mst_req_o(mid23_req), .mst_rsp_i(mid23_rsp));
      g6lc_apu_tdma #(.Enable(1'b1),
                      .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_vg_dma_top (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .a_req_i(mid01_req), .a_rsp_o(mid01_rsp),
        .b_req_i(mid23_req), .b_rsp_o(mid23_rsp),
        .mst_req_o(dma_req_o[0]), .mst_rsp_i(dma_rsp_i[0]));
      for (genvar c = 1; c < ExtDmaPorts; c++) begin : g_tie4
        assign dma_req_o[c] = '0;
      end
    end
    assign scanout_enabled_o   = vg_scanout.enabled;
    assign scanout_res_id_o    = vg_scanout.res_id;
    assign scanout_base_addr_o = vg_scanout.base_addr;
    assign scanout_stride_o    = vg_scanout.stride;
    assign scanout_width_o     = vg_scanout.width;
    assign scanout_height_o    = vg_scanout.height;
    assign scanout_format_o    = vg_scanout.format;
    assign scanout_flush_seq_o = vg_scanout.flush_seq;
    assign be_notify_clr = vg_notify_clr;
    assign be_reset_ack  = vg_reset_done;
    assign be_reset_done = vg_reset_done;
    assign be_idle       = {APU_NUM_QUEUES{vg_idle}};
    assign be_stop_ack   = stop_req & {APU_NUM_QUEUES{vg_idle}};
    assign be_used_ctx   = '0;
    assign be_used_fence = '0;
    assign used_ready_o  = 1'b0;
    assign svc_idle      = vg_idle;
    // mailbox window answers SLVERR outright — mbox_req_o.valid is
    // gated off in the lite, so a `ready: mbox_req.valid` rsp would
    // hang a control access instead of completing it.
    assign mbox_rsp = '{rdata: '0, error: 1'b1, ready: 1'b1};
    // the firmware backend input ports do not feed this backend
    logic unused_venus;
    assign unused_venus = used_valid_i | (|used_qid_i) | (|used_context_i) |
                          (|used_fence_i) | (|used_len_i) |
                          backend_reset_done_i | (|backend_idle_i) |
                          (|mbox_req.addr) | mbox_req.write |
                          (|mbox_req.wdata) | (|mbox_req.wstrb) |
                          mbox_req.valid;
  end else if (MemEn && ExecWant) begin : gen_both
    assign be_used_v    = used_valid_i;
    assign be_used_qid  = used_qid_i;
    assign be_used_ctx  = used_context_i;
    assign be_used_fence= used_fence_i;
    assign be_used_len  = used_len_i;
    assign used_ready_o = be_used_rdy;
    assign be_notify_clr = '0;
    assign be_reset_ack  = 1'b0;
    assign be_stop_ack   = '0;
    assign be_reset_done = backend_reset_done_i;
    assign be_idle       = backend_idle_i;
    // §display: no Venus scanout off the gen_venus path
    assign {scanout_enabled_o, scanout_res_id_o, scanout_base_addr_o,
            scanout_stride_o, scanout_width_o, scanout_height_o,
            scanout_format_o, scanout_flush_seq_o, scanout_flush_o} = '0;
    g6lc_apu_sched #(
      .ApuCfg(ApuCfg), .Enable(1'b1),
      .dma_req_t(dma_req_t), .dma_rsp_t(dma_rsp_t)
    ) i_sched (
      .clk_i, .rst_ni, .testmode_i,
      .req_i(mbox_req), .rsp_o(mbox_rsp),
      .cancel_i(reset_req),
      .idle_o(svc_idle), .bus_fault_o,
      .dma_req_o(dma_req_o[0]), .dma_rsp_i(dma_rsp_i[0])
    );
    for (genvar c = 1; c < ExtDmaPorts; c++) begin : g_both_tie
      assign dma_req_o[c] = '0;
    end
  end else if (MemEn) begin : gen_mem
    assign be_used_v    = used_valid_i;
    assign be_used_qid  = used_qid_i;
    assign be_used_ctx  = used_context_i;
    assign be_used_fence= used_fence_i;
    assign be_used_len  = used_len_i;
    assign used_ready_o = be_used_rdy;
    assign be_notify_clr = '0;
    assign be_reset_ack  = 1'b0;
    assign be_stop_ack   = '0;
    assign be_reset_done = backend_reset_done_i;
    assign be_idle       = backend_idle_i;
    // §display: no Venus scanout off the gen_venus path
    assign {scanout_enabled_o, scanout_res_id_o, scanout_base_addr_o,
            scanout_stride_o, scanout_width_o, scanout_height_o,
            scanout_format_o, scanout_flush_seq_o, scanout_flush_o} = '0;
    logic cmd_held;
    logic mem_idle;
    apu_mem_op_e op;
    apu_map_insert_t insert;
    apu_map_lookup_t lookup;
    apu_map_inval_t inval;
    apu_sg_load_t sg_load;
    apu_dma_mapping_t sg_list, sg_back, cmd_map, lmap;
    apu_sg_query_t sg_query;
    apu_cmd_req_t cmd;
    apu_dma_read_req_t cmd_dma;
    apu_used_req_t used;
    apu_exec_job_t unused_exec;
    apu_map_cpl_t cpl;
    logic op_v, op_r, cpl_v, cpl_r;
    logic crv, crr, crdv, crdr;
    logic [31:0] croff;
    logic [63:0] crdata;

    assign svc_idle = mem_idle;
    g6lc_apu_mbox #(.ApuCfg(ApuCfg)) i_mbox (
      .clk_i, .rst_ni, .testmode_i, .enable_i(1'b1), .cancel_i(reset_req),
      .req_i(mbox_req), .rsp_o(mbox_rsp),
      .op_valid_o(op_v), .op_ready_i(op_r), .op_o(op),
      .insert_o(insert), .lookup_o(lookup), .inval_o(inval),
      .sg_load_o(sg_load), .sg_list_o(sg_list), .sg_backing_o(sg_back),
      .sg_query_o(sg_query), .cmd_o(cmd), .cmd_dma_o(cmd_dma), .cmd_map_o(cmd_map),
      .used_o(used), .exec_o(unused_exec), .op_cpl_valid_i(cpl_v), .op_cpl_ready_o(cpl_r), .op_cpl_i(cpl),
      .lookup_mapping_i(lmap), .cmd_rd_valid_o(crv), .cmd_rd_ready_i(crr),
      .cmd_rd_offset_o(croff), .cmd_rd_data_valid_i(crdv),
      .cmd_rd_data_ready_o(crdr), .cmd_rd_data_i(crdata),
      .idle_i(mem_idle), .cmd_held_i(cmd_held)
    );
    g6lc_apu_mem #(.ApuCfg(ApuCfg), .axi_req_t(dma_req_t), .axi_rsp_t(dma_rsp_t)) i_mem (
      .clk_i, .rst_ni, .testmode_i, .enable_i(1'b1),
      .cancel_i(reset_req), .invalidate_i(reset_req),
      .op_valid_i(op_v), .op_ready_o(op_r), .op_i(op),
      .insert_i(insert), .lookup_i(lookup), .inval_i(inval),
      .sg_load_i(sg_load), .sg_list_i(sg_list), .sg_backing_i(sg_back),
      .sg_query_i(sg_query), .cmd_i(cmd), .cmd_dma_i(cmd_dma), .cmd_map_i(cmd_map),
      .used_i(used), .op_cpl_valid_o(cpl_v), .op_cpl_ready_i(cpl_r), .op_cpl_o(cpl),
      .lookup_mapping_o(lmap), .cmd_rd_valid_i(crv), .cmd_rd_ready_o(crr),
      .cmd_rd_offset_i(croff), .cmd_rd_data_valid_o(crdv),
      .cmd_rd_data_ready_i(crdr), .cmd_rd_data_o(crdata),
      .idle_o(mem_idle), .cmd_held_o(cmd_held), .bus_fault_o,
      .axi_req_o(dma_req_o[0]), .axi_rsp_i(dma_rsp_i[0])
    );
    for (genvar c = 1; c < ExtDmaPorts; c++) begin : g_mem_tie
      assign dma_req_o[c] = '0;
    end
  end else if (ExecWant) begin : gen_exec
    assign be_used_v    = used_valid_i;
    assign be_used_qid  = used_qid_i;
    assign be_used_ctx  = used_context_i;
    assign be_used_fence= used_fence_i;
    assign be_used_len  = used_len_i;
    assign used_ready_o = be_used_rdy;
    assign be_notify_clr = '0;
    assign be_reset_ack  = 1'b0;
    assign be_stop_ack   = '0;
    assign be_reset_done = backend_reset_done_i;
    assign be_idle       = backend_idle_i;
    // §display: no Venus scanout off the gen_venus path
    assign {scanout_enabled_o, scanout_res_id_o, scanout_base_addr_o,
            scanout_stride_o, scanout_width_o, scanout_height_o,
            scanout_format_o, scanout_flush_seq_o, scanout_flush_o} = '0;
    apu_mem_op_e op;
    apu_exec_job_t job;
    apu_map_cpl_t cpl;
    logic op_v, op_r, cpl_v, cpl_r, exec_idle;

    assign bus_fault_o = 1'b0;
    for (genvar c = 0; c < ExtDmaPorts; c++) begin : g_exec_tie
      assign dma_req_o[c] = '0;
    end
    assign svc_idle = exec_idle;
    g6lc_apu_mbox #(.ApuCfg(ApuCfg)) i_mbox (
      .clk_i, .rst_ni, .testmode_i, .enable_i(1'b1), .cancel_i(reset_req),
      .req_i(mbox_req), .rsp_o(mbox_rsp),
      .op_valid_o(op_v), .op_ready_i(op_r), .op_o(op),
      .insert_o(), .lookup_o(), .inval_o(),
      .sg_load_o(), .sg_list_o(), .sg_backing_o(),
      .sg_query_o(), .cmd_o(), .cmd_dma_o(), .cmd_map_o(),
      .used_o(), .exec_o(job),
      .op_cpl_valid_i(cpl_v), .op_cpl_ready_o(cpl_r), .op_cpl_i(cpl),
      .lookup_mapping_i('0), .cmd_rd_valid_o(), .cmd_rd_ready_i(1'b0),
      .cmd_rd_offset_o(), .cmd_rd_data_valid_i(1'b0),
      .cmd_rd_data_ready_o(), .cmd_rd_data_i('0),
      .idle_i(exec_idle), .cmd_held_i(1'b0)
    );
    g6lc_apu_exec_bind #(.ApuCfg(ApuCfg)) i_bind (
      .clk_i, .rst_ni, .testmode_i, .enable_i(1'b1), .cancel_i(reset_req),
      .op_valid_i(op_v), .op_ready_o(op_r), .op_i(op), .exec_i(job),
      .op_cpl_valid_o(cpl_v), .op_cpl_ready_i(cpl_r), .op_cpl_o(cpl),
      .idle_o(exec_idle)
    );
  end else begin : gen_off
    assign be_used_v    = used_valid_i;
    assign be_used_qid  = used_qid_i;
    assign be_used_ctx  = used_context_i;
    assign be_used_fence= used_fence_i;
    assign be_used_len  = used_len_i;
    assign used_ready_o = be_used_rdy;
    assign be_notify_clr = '0;
    assign be_reset_ack  = 1'b0;
    assign be_stop_ack   = '0;
    assign be_reset_done = backend_reset_done_i;
    assign be_idle       = backend_idle_i;
    // §display: no Venus scanout off the gen_venus path
    assign {scanout_enabled_o, scanout_res_id_o, scanout_base_addr_o,
            scanout_stride_o, scanout_width_o, scanout_height_o,
            scanout_format_o, scanout_flush_seq_o, scanout_flush_o} = '0;
    assign svc_idle = 1'b1;
    assign bus_fault_o = 1'b0;
    for (genvar c = 0; c < ExtDmaPorts; c++) begin : g_off_tie
      assign dma_req_o[c] = '0;
    end
    assign mbox_rsp = '{rdata: '0, error: 1'b1, ready: mbox_req.valid};
  end
endmodule

// Single-DMA-port SoC wrapper (100% port-compatible with existing SoC / TB
// callers; multi-channel external AXI4 callers instantiate g6lc_apu_sys_mc).
module g6lc_apu_sys
  import g6lc_apu_cfg_pkg::*;
  import g6lc_apu_pkg::*;
  import g6lc_apu_bus_pkg::*;
#(
  parameter apu_cfg_t ApuCfg = ApuOff,
  parameter config_pkg::cva6_cfg_t CoreCfg = config_pkg::cva6_cfg_t'(0),
  parameter int unsigned AliveTickLog2 = 20,
  parameter int unsigned WorkBudgetLog2 = 30,
  parameter type axi_req_t = apu_axi_req_t,
  parameter type axi_rsp_t = apu_axi_resp_t,
  parameter type dma_req_t = apu_dma_axi_req_t,
  parameter type dma_rsp_t = apu_dma_axi_resp_t
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  axi_req_t guest_req_i,
  output axi_rsp_t guest_rsp_o,
  input  axi_req_t control_req_i,
  output axi_rsp_t control_rsp_o,
  input  logic control_aw_authorized_i,
  input  logic control_ar_authorized_i,
  output logic guest_irq_o,
  output logic control_irq_o,
  output apu_vq_state_t vq_state_o [APU_NUM_QUEUES],
  output logic [APU_NUM_QUEUES-1:0] queue_enable_o,
  output logic backend_reset_req_o,
  output logic [APU_NUM_QUEUES-1:0] backend_queue_stop_req_o,
  input  logic backend_reset_done_i,
  input  logic [APU_NUM_QUEUES-1:0] backend_idle_i,
  input  logic used_valid_i,
  input  logic [31:0] used_qid_i,
  input  logic [31:0] used_context_i,
  input  logic [63:0] used_fence_i,
  input  logic [31:0] used_len_i,
  output logic used_ready_o,
  input  logic cfg_display_event_i,
  output logic bus_fault_o,
  output dma_req_t dma_req_o,
  input  dma_rsp_t dma_rsp_i,
  input  logic guest_hold_i,
  input  logic [31:0] guest_epoch_i,
  input  logic ctrl_hold_i,
  input  logic [31:0] ctrl_epoch_i,
  output logic [31:0] epoch_o,
  output logic        scanout_enabled_o,
  output logic [31:0] scanout_res_id_o,
  output logic [63:0] scanout_base_addr_o,
  output logic [31:0] scanout_stride_o,
  output logic [15:0] scanout_width_o,
  output logic [15:0] scanout_height_o,
  output logic [7:0]  scanout_format_o,
  output logic [15:0] scanout_flush_seq_o,
  output logic        scanout_flush_o
);
  dma_req_t mc_req [0:0];
  dma_rsp_t mc_rsp [0:0];
  assign dma_req_o = mc_req[0];
  assign mc_rsp[0] = dma_rsp_i;

  g6lc_apu_sys_mc #(
    .ApuCfg(apu_force_single_ext_dma(ApuCfg)),
    .CoreCfg(CoreCfg),
    .AliveTickLog2(AliveTickLog2),
    .WorkBudgetLog2(WorkBudgetLog2),
    .axi_req_t(axi_req_t),
    .axi_rsp_t(axi_rsp_t),
    .dma_req_t(dma_req_t),
    .dma_rsp_t(dma_rsp_t),
    .ExtDmaPorts(1)
  ) i_sys_mc (
    .clk_i, .rst_ni, .testmode_i,
    .guest_req_i, .guest_rsp_o, .control_req_i, .control_rsp_o,
    .control_aw_authorized_i, .control_ar_authorized_i,
    .guest_irq_o, .control_irq_o, .vq_state_o, .queue_enable_o,
    .backend_reset_req_o, .backend_queue_stop_req_o,
    .backend_reset_done_i, .backend_idle_i,
    .used_valid_i, .used_qid_i, .used_context_i, .used_fence_i, .used_len_i,
    .used_ready_o, .cfg_display_event_i, .bus_fault_o,
    .dma_req_o(mc_req), .dma_rsp_i(mc_rsp),
    .guest_hold_i, .guest_epoch_i, .ctrl_hold_i, .ctrl_epoch_i, .epoch_o,
    .scanout_enabled_o, .scanout_res_id_o, .scanout_base_addr_o,
    .scanout_stride_o, .scanout_width_o, .scanout_height_o,
    .scanout_format_o, .scanout_flush_seq_o, .scanout_flush_o
  );
endmodule
