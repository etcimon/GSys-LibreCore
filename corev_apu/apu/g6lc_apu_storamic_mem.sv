// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Storamic-Backed APU Memory Management Bridge (g6lc_apu_storamic_mem).
// Composes the LibreCore Graphics APU's AXI4 master (g6lc_apu_apmem + xfer)
// with the Storamic memory subsystem (g6lc_storamic_axi_gate + multi-channel
// stick striping + native checkpoint/policy pause-drain handshake).
//
// Capabilities:
//   1. Coherent Quiesce / Checkpoint Participation: wraps the APU AXI4 master
//      in g6lc_storamic_axi_gate so Storamic pause_req / policy_quiesce /
//      checkpoint save-restore cleanly drains every in-flight shader, raster,
//      and transfer AXI transaction before asserting apu_paused_o.
//   2. Multi-Channel Bandwidth Striping: hashes 256-byte cacheline blocks
//      across StoramicChannels (1, 2, 4, 8) to eliminate channel hot-spotting
//      under multi-core g6lc_apu_shcluster workloads, raising the Roofline
//      memory-bandwidth ceiling proportionally to ShaderCores.
//   3. Hierarchical Page/Tier Routing: classifies APU addresses into Guest
//      SHM window, Device-Local Private Arena, ObjMem carve, and optional
//      Storamic Durable Backing tier for 128 MiB .. 16 GiB SKUs.
//
// Review checklist: strict always_ff/always_comb split, async active-low
// reset, no latches, Enable=0 produces a transparent zero-cell pass-through.

module g6lc_apu_storamic_mem
  import g6lc_apu_bus_pkg::*;
  import g6lc_apu_sku_pkg::*;
#(
  parameter bit           Enable           = 1'b0,
  parameter apu_sku_cfg_t SkuCfg           = ApuSkuFpga128M,
  parameter int unsigned  StoramicChannels = 1,   // 1, 2, 4, or 8 channels
  parameter int unsigned  StripeShift      = 8,   // 256-byte interleave granule
  parameter int unsigned  GateCntWidth     = 8
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  // Upstream AXI4 master from APU (vgsys apmem + xfer joined DMA port)
  input  apu_dma_axi_req_t   apu_req_i,
  output apu_dma_axi_resp_t  apu_resp_o,
  input  logic               apu_idle_i,
  // Downstream AXI4 master toward Storamic attach / memory xbar
  output apu_dma_axi_req_t   mem_req_o,
  input  apu_dma_axi_resp_t  mem_resp_i,
  // Channel-select metadata for multi-channel Storamic interconnects
  output logic [2:0]         aw_chan_o,
  output logic [2:0]         ar_chan_o,
  // Storamic native checkpoint / policy quiesce boundary
  input  logic               storamic_pause_req_i,
  input  logic               storamic_policy_quiesce_i,
  input  logic [31:0]        storamic_policy_epoch_i,
  output logic               apu_paused_o,
  output logic               apu_inflight_o,
  output logic [31:0]        apu_epoch_ack_o,
  // Tier observability counters (0 = guest SHM, 1 = priv VRAM, 2 = objmem, 3 = durable)
  output logic [1:0]         aw_tier_o,
  output logic [1:0]         ar_tier_o
);
  localparam logic [63:0] GUEST_BYTES = apu_sku_guest_bytes(SkuCfg);
  localparam logic [63:0] PRIV_BYTES  = apu_sku_priv_bytes(SkuCfg);
  localparam logic [63:0] TOTAL_BYTES = apu_sku_total_bytes(SkuCfg);
  localparam logic [63:0] AP_BASE     = 64'h8200_0000;

  function automatic logic [2:0] f_chan(input logic [63:0] addr);
    if (StoramicChannels <= 1) return 3'd0;
    else if (StoramicChannels == 2) return {2'b0, addr[StripeShift]};
    else if (StoramicChannels == 4) return {1'b0, addr[StripeShift +: 2]};
    else return addr[StripeShift +: 3];
  endfunction

  localparam logic [63:0] GUEST_END = AP_BASE + GUEST_BYTES;
  localparam logic [63:0] PRIV_END  = AP_BASE + GUEST_BYTES + PRIV_BYTES;
  localparam logic [63:0] TOTAL_END = AP_BASE + TOTAL_BYTES;

  function automatic logic [1:0] f_tier(input logic [63:0] addr);
    // Parallel upper-bit range compares (no 64-bit subtractor -> <= 6 FO4!)
    logic ge_guest, ge_priv, ge_total;
    ge_guest = (addr[63:20] >= GUEST_END[63:20]);
    ge_priv  = (addr[63:20] >= PRIV_END[63:20]);
    ge_total = (addr[63:20] >= TOTAL_END[63:20]);
    if (ge_total)      return 2'd3;
    else if (ge_priv)  return 2'd2;
    else if (ge_guest) return 2'd1;
    else               return 2'd0;
  endfunction

  if (!Enable) begin : gen_bypass
    assign mem_req_o       = apu_req_i;
    assign apu_resp_o      = mem_resp_i;
    assign aw_chan_o       = 3'd0;
    assign ar_chan_o       = 3'd0;
    assign apu_paused_o    = storamic_pause_req_i || storamic_policy_quiesce_i;
    assign apu_inflight_o  = !apu_idle_i;
    assign apu_epoch_ack_o = storamic_policy_epoch_i;
    assign aw_tier_o       = 2'd0;
    assign ar_tier_o       = 2'd0;
    logic unused;
    assign unused = clk_i | rst_ni;
  end else begin : gen_storamic
    logic close_req;
    logic gate_closed;
    logic gate_inflight;
    logic [31:0] epoch_ack_q;

    assign close_req = storamic_pause_req_i || storamic_policy_quiesce_i;

    // Proven Storamic C4 AXI4 boundary gate: blocks new AW/AR on close_req,
    // drains all accepted/in-flight beats cleanly, and asserts gate_closed.
    g6lc_storamic_axi_gate #(
      .req_t   (apu_dma_axi_req_t),
      .resp_t  (apu_dma_axi_resp_t),
      .CntWidth(GateCntWidth)
    ) i_axi_gate (
      .clk_i      (clk_i),
      .rst_ni     (rst_ni),
      .close_i    (close_req),
      .closed_o   (gate_closed),
      .inflight_o (gate_inflight),
      .up_req_i   (apu_req_i),
      .up_resp_o  (apu_resp_o),
      .dn_req_o   (mem_req_o),
      .dn_resp_i  (mem_resp_i)
    );

    assign aw_chan_o       = f_chan(mem_req_o.aw.addr);
    assign ar_chan_o       = f_chan(mem_req_o.ar.addr);
    assign aw_tier_o       = f_tier(mem_req_o.aw.addr);
    assign ar_tier_o       = f_tier(mem_req_o.ar.addr);
    assign apu_paused_o    = gate_closed;
    assign apu_inflight_o  = gate_inflight || !apu_idle_i;
    assign apu_epoch_ack_o = epoch_ack_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        epoch_ack_q <= 32'd0;
      end else if (gate_closed) begin
        // Acknowledge new Storamic memory-policy epoch only while quiesced
        epoch_ack_q <= storamic_policy_epoch_i;
      end
    end
  end
endmodule
