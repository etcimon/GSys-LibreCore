// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// hyp8 SoC endpoint wrapper for the first-party G6LC virtio-net controller.
// This wrapper is package-typed for the hyp8 fabric: one AXI slave window at
// the legacy Ethernet aperture and one dedicated AXI DMA master port.

module g6lc_net_soc_ep #(
  parameter int unsigned NumPorts = 1,
  parameter int unsigned QueueDepth = 256,
  parameter int unsigned SpeedMbps = 1000,
  // Packed per-port Mbit/s table; entry zero inherits scalar SpeedMbps.
  parameter [255:0]      PortSpeedMbps = 256'h0,
  parameter [63:0]    DeviceFeatures = 64'h8000_0101_0001_002b,
  parameter bit          CacheInvalEn = 1'b1,
  parameter int unsigned PhyMode = 0,
  parameter [47:0]       MacBase = 48'h02_00_00_00_00_01,
  parameter int unsigned Mtu = 1500,
  parameter bit          LoopbackEn = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic testmode_i,
  input  logic [NumPorts-1:0] link_up_i,
  input  logic [NumPorts-1:0] pcs_hi_ber_i,
  input  logic [NumPorts-1:0] pma_tx_overflow_i,
  input  logic [NumPorts-1:0] pma_tx_underflow_i,
  input  logic [NumPorts-1:0] pma_rx_bit_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_block_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_cc_underflow_i,
  input  g6lc_axi_soc::req_slv_t  net_slv_req_i,
  output g6lc_axi_soc::resp_slv_t net_slv_resp_o,
  output g6lc_axi::req_t          dma_req_o,
  input  g6lc_axi::resp_t         dma_resp_i,
  output logic                    inval_valid_o,
  output logic [63:0]             inval_addr_o,
  input  logic                    inval_ready_i,
  input  logic                    inval_done_i,
  // External wire-byte PHY/packet-reactor seam. TX is always observable;
  // RX inputs are used when LoopbackEn=0. The stream carries Ethernet wire
  // octets including preamble/FCS, one byte per valid/ready beat.
  output logic [NumPorts-1:0]     eth_tx_valid_o,
  input  logic [NumPorts-1:0]     eth_tx_ready_i,
  output logic [NumPorts*8-1:0]   eth_tx_data_o,
  output logic [NumPorts-1:0]     eth_tx_sof_o,
  output logic [NumPorts-1:0]     eth_tx_eof_o,
  input  logic [NumPorts-1:0]     eth_rx_valid_i,
  output logic [NumPorts-1:0]     eth_rx_ready_o,
  input  logic [NumPorts*8-1:0]   eth_rx_data_i,
  input  logic [NumPorts-1:0]     eth_rx_last_i,
  output logic [NumPorts-1:0]     irqs_o,
  output logic                    legacy_irq_o
);

  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;
  logic native_sel, legacy_sel;
  logic [31:0] switch_rdata, native_rdata, legacy_rdata;
  logic switch_error, native_error, legacy_error;
  logic legacy_irq;
  logic [NumPorts*4-1:0] net_byte_len;
  logic [NumPorts-1:0] net_irq;
  logic [NumPorts-1:0] net_mrv, net_mrr, net_mrw, net_msrv;
  logic [NumPorts*64-1:0] net_ma;
  logic [NumPorts*3-1:0] net_ml;
  logic [NumPorts*64-1:0] net_mwd;
  logic [NumPorts*8-1:0] net_mws;
  logic [NumPorts*64-1:0] net_mrd;
  logic [NumPorts-1:0] net_txv, net_txr, net_txs, net_txe, net_rxv, net_rxr, net_rxl;
  logic [NumPorts*8-1:0] net_txd, net_rxd;
  logic [NumPorts-1:0] wire_txv, wire_txr, wire_txs, wire_txe;
  logic [NumPorts*8-1:0] wire_txd;
  logic [NumPorts-1:0] wire_rxv, wire_rxr, wire_rxl;
  logic [NumPorts*8-1:0] wire_rxd;
  logic legq_txv, legq_txr, legq_txl, legq_rxr;
  logic [7:0] legq_txd;
  logic legmac_txv, legmac_txr, legmac_txs, legmac_txe;
  logic [7:0] legmac_txd;
  logic legcrc_start, legcrc_valid;
  logic [7:0] legcrc_data;
  logic [31:0] legcrc_fcs;
  logic legmac_rxr, legmac_rxv, legmac_rxl, legmac_rxe;
  logic legacy_rx_valid, legacy_rx_last;
  logic [7:0] legacy_rx_data;
  logic [7:0] legmac_rxd;
  logic [15:0] legmac_rxlen;
  logic fork_rx_ready;

  logic arb_mrv, arb_mrr, arb_mrw, arb_msrv;
  logic [63:0] arb_ma, arb_mwd, arb_mrd;
  logic [2:0] arb_ml;
  logic [7:0] arb_mws;
  logic nd_req, nd_gnt, nd_we, nd_rvalid, nd_err;
  logic [63:0] nd_addr, nd_wdata, nd_rdata;
  logic [7:0] nd_be;
  g6lc_axi::req_t net_up_req;
  g6lc_axi::resp_t net_up_resp;
  assign net_up_req = '0;
  assign net_byte_len = {NumPorts{4'd1}};

  g6lc_net_axi_slave32 #(
    .AxiIdWidth(g6lc_axi_soc::IdWidthSlave), .AxiUserWidth(g6lc_axi_soc::UserWidth)
  ) i_net_axi_slave (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .aw_id_i(net_slv_req_i.aw.id), .aw_addr_i(net_slv_req_i.aw.addr),
    .aw_len_i(net_slv_req_i.aw.len), .aw_size_i(net_slv_req_i.aw.size),
    .aw_valid_i(net_slv_req_i.aw_valid), .aw_ready_o(net_slv_resp_o.aw_ready),
    .w_data_i(net_slv_req_i.w.data), .w_strb_i(net_slv_req_i.w.strb),
    .w_last_i(net_slv_req_i.w.last), .w_valid_i(net_slv_req_i.w_valid),
    .w_ready_o(net_slv_resp_o.w_ready),
    .b_id_o(net_slv_resp_o.b.id), .b_resp_o(net_slv_resp_o.b.resp),
    .b_user_o(net_slv_resp_o.b.user), .b_valid_o(net_slv_resp_o.b_valid),
    .b_ready_i(net_slv_req_i.b_ready),
    .ar_id_i(net_slv_req_i.ar.id), .ar_addr_i(net_slv_req_i.ar.addr),
    .ar_len_i(net_slv_req_i.ar.len), .ar_size_i(net_slv_req_i.ar.size),
    .ar_valid_i(net_slv_req_i.ar_valid), .ar_ready_o(net_slv_resp_o.ar_ready),
    .r_id_o(net_slv_resp_o.r.id), .r_data_o(net_slv_resp_o.r.data),
    .r_resp_o(net_slv_resp_o.r.resp), .r_last_o(net_slv_resp_o.r.last),
    .r_user_o(net_slv_resp_o.r.user), .r_valid_o(net_slv_resp_o.r_valid),
    .r_ready_i(net_slv_req_i.r_ready),
    .reg_req_o(net_reg_req), .reg_we_o(net_reg_we), .reg_addr_o(net_reg_addr),
    .reg_wdata_o(net_reg_wdata), .reg_wstrb_o(net_reg_wstrb),
    .reg_rdata_i(net_reg_rdata), .reg_error_i(net_reg_error)
  );

  g6lc_net_virtio_switch #(
    .NumPorts(NumPorts), .QueueDepth(QueueDepth), .SpeedMbps(SpeedMbps),
    .PortSpeedMbps(PortSpeedMbps), .Mtu(Mtu),
    .DeviceFeatures(DeviceFeatures), .MacBase(MacBase)
  ) i_g6lc_net (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i),
    .req_i(net_reg_req && !native_sel && !legacy_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(switch_rdata),
    .rvalid_o(), .error_o(switch_error), .irq_o(net_irq),
    .mem_req_valid_o(net_mrv), .mem_req_ready_i(net_mrr), .mem_req_write_o(net_mrw),
    .mem_addr_o(net_ma), .mem_len_o(net_ml), .mem_wdata_o(net_mwd), .mem_wstrb_o(net_mws),
    .mem_rsp_valid_i(net_msrv), .mem_rdata_i(net_mrd),
    .eth_tx_valid_o(net_txv), .eth_tx_ready_i(net_txr), .eth_tx_data_o(net_txd),
    .eth_tx_sof_o(net_txs), .eth_tx_eof_o(net_txe),
    .eth_rx_valid_i(net_rxv), .eth_rx_ready_o(net_rxr), .eth_rx_data_i(net_rxd),
    .eth_rx_last_i(net_rxl)
  );

  assign native_sel = net_reg_addr[15:12] == 4'hf;
  assign legacy_sel = (net_reg_addr >= 16'h0800 && net_reg_addr < 16'h0900) ||
                      (net_reg_addr >= 16'h1000 && net_reg_addr < 16'h2000) ||
                      (net_reg_addr >= 16'h4000 && net_reg_addr < 16'h8000);
  assign net_reg_rdata = native_sel ? native_rdata :
                         legacy_sel ? legacy_rdata : switch_rdata;
  assign net_reg_error = native_sel ? native_error :
                         legacy_sel ? legacy_error : switch_error;

  // Legacy lowRISC-compatible personality. It occupies the historical CSR
  // and frame-buffer apertures below the virtio-mmio slots. The MAC below
  // frames legacy TX bytes onto the same wire seam as virtio port zero and
  // strips received wire frames back into the legacy ring buffers.
  g6lc_net_legacy32 i_legacy_regs (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .req_i(net_reg_req && legacy_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb),
    .rdata_o(legacy_rdata), .rvalid_o(), .error_o(legacy_error),
    .irq_o(legacy_irq), .phy_mdio_i(1'b1), .phy_mdio_o(), .phy_mdio_oe_o(), .phy_mdc_o(),
    .tx_valid_o(legq_txv), .tx_ready_i(legq_txr), .tx_data_o(legq_txd), .tx_last_o(legq_txl),
    .rx_valid_i(legmac_rxv), .rx_ready_o(legq_rxr), .rx_data_i(legmac_rxd),
    .rx_last_i(legmac_rxl), .rx_error_i(legmac_rxe), .rx_len_i(legmac_rxlen)
  );

  g6lc_net_crc32 i_legacy_crc (
    .clk_i(clk_i), .rst_ni(rst_ni), .start_i(legcrc_start), .valid_i(legcrc_valid),
    .data_i(legcrc_data), .crc_o(), .fcs_o(legcrc_fcs)
  );

  g6lc_net_mac_tx i_legacy_mac_tx (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .s_valid_i(legq_txv), .s_ready_o(legq_txr), .s_data_i(legq_txd), .s_last_i(legq_txl),
    .m_valid_o(legmac_txv), .m_ready_i(legmac_txr), .m_data_o(legmac_txd),
    .m_sof_o(legmac_txs), .m_eof_o(legmac_txe),
    .crc_start_o(legcrc_start), .crc_valid_o(legcrc_valid), .crc_data_o(legcrc_data),
    .crc_fcs_i(legcrc_fcs)
  );

  g6lc_net_mac_rx i_legacy_mac_rx (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .s_valid_i(legacy_rx_valid), .s_ready_o(legmac_rxr),
    .s_data_i(legacy_rx_data), .s_last_i(legacy_rx_last),
    .m_valid_o(legmac_rxv), .m_ready_i(legq_rxr), .m_data_o(legmac_rxd),
    .m_last_o(legmac_rxl), .m_error_o(legmac_rxe), .m_len_o(legmac_rxlen)
  );

  // Port zero carries the legacy compatibility stream. Additional virtio
  // ports retain independent unshared wire streams.
  g6lc_net_frame_mux i_port0_frame_mux (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .a_valid_i(net_txv[0]), .a_ready_o(net_txr[0]), .a_data_i(net_txd[7:0]),
    .a_sof_i(net_txs[0]), .a_eof_i(net_txe[0]),
    .b_valid_i(legmac_txv), .b_ready_o(legmac_txr), .b_data_i(legmac_txd),
    .b_sof_i(legmac_txs), .b_eof_i(legmac_txe),
    .m_valid_o(wire_txv[0]), .m_ready_i(wire_txr[0]), .m_data_o(wire_txd[7:0]),
    .m_sof_o(wire_txs[0]), .m_eof_o(wire_txe[0])
  );

  for (genvar lp = 1; lp < NumPorts; lp++) begin : gen_legacy_passthrough_tx
    assign wire_txv[lp] = net_txv[lp];
    assign net_txr[lp] = wire_txr[lp];
    assign wire_txd[lp*8 +: 8] = net_txd[lp*8 +: 8];
    assign wire_txs[lp] = net_txs[lp];
    assign wire_txe[lp] = net_txe[lp];
  end

  // Native G6LC personality: capability/status diagnostics plus non-invasive
  // wire counters. It is deliberately independent of the stock virtio path.
  g6lc_net_native_regs #(
    .NumPorts(NumPorts), .DataWidth(8), .PhyMode(PhyMode), .QueueDepth(QueueDepth),
    .SpeedMbps(SpeedMbps), .PortSpeedMbps(PortSpeedMbps), .Mtu(Mtu),
    .CacheInvalEn(CacheInvalEn), .MacBase(MacBase), .DeviceFeatures(DeviceFeatures)
  ) i_native_regs (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
    .req_i(net_reg_req && native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb),
    .rdata_o(native_rdata), .error_o(native_error), .link_up_i(link_up_i),
    .pcs_hi_ber_i(pcs_hi_ber_i), .pma_tx_overflow_i(pma_tx_overflow_i),
    .pma_tx_underflow_i(pma_tx_underflow_i), .pma_rx_bit_overflow_i(pma_rx_bit_overflow_i),
    .pma_rx_block_overflow_i(pma_rx_block_overflow_i),
    .pma_rx_cc_underflow_i(pma_rx_cc_underflow_i),
    .tx_beat_valid_i(net_txv & net_txr), .tx_beat_bytes_i(net_byte_len),
    .tx_frame_valid_i((net_txv & net_txr) & net_txe),
    .rx_beat_valid_i(net_rxv & net_rxr), .rx_beat_bytes_i(net_byte_len),
    .rx_frame_valid_i((net_rxv & net_rxr) & net_rxl),
    .tx_used_event_i('0), .rx_used_event_i('0)
  );

  assign eth_tx_valid_o = wire_txv;
  assign eth_tx_data_o  = wire_txd;
  assign eth_tx_sof_o   = wire_txs;
  assign eth_tx_eof_o   = wire_txe;

  if (LoopbackEn) begin : gen_phy_loopback
    for (genvar p = 0; p < NumPorts; p++) begin : gen_port_loopback
      g6lc_net_loopback #(.Depth(2048)) i_loopback (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .tx_valid_i(wire_txv[p]), .tx_ready_o(wire_txr[p]),
        .tx_data_i(wire_txd[p*8 +: 8]), .tx_eof_i(wire_txe[p]),
        .rx_valid_o(wire_rxv[p]), .rx_ready_i(wire_rxr[p]),
        .rx_data_o(wire_rxd[p*8 +: 8]), .rx_last_o(wire_rxl[p])
      );
    end
    // External RX is intentionally inactive in simulation loopback mode.
    assign eth_rx_ready_o = '0;
  end else begin : gen_external_phy
    // Production seam: no implicit wire loopback or TX sink. A board PHY,
    // PCS adapter, or packet reactor must consume TX and supply RX.
    assign wire_txr = eth_tx_ready_i;
    assign wire_rxv = eth_rx_valid_i;
    assign wire_rxd = eth_rx_data_i;
    assign wire_rxl = eth_rx_last_i;
    assign eth_rx_ready_o = wire_rxr;
  end

  // Broadcast the port-zero wire stream to the virtio and legacy receive
  // paths through independent queues. A purely combinational joint-ready
  // broadcast forms a valid/ready loop through the receive engines; the fork
  // preserves independent backpressure without letting either consumer run
  // ahead or lose bytes.
  g6lc_net_rx_fork i_port0_rx_fork (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .s_valid_i(wire_rxv[0]), .s_ready_o(fork_rx_ready),
    .s_data_i(wire_rxd[7:0]), .s_last_i(wire_rxl[0]),
    .a_valid_o(net_rxv[0]), .a_ready_i(net_rxr[0]),
    .a_data_o(net_rxd[7:0]), .a_last_o(net_rxl[0]),
    .b_valid_o(legacy_rx_valid), .b_ready_i(legmac_rxr),
    .b_data_o(legacy_rx_data), .b_last_o(legacy_rx_last)
  );
  assign wire_rxr[0] = fork_rx_ready;
  for (genvar rfp = 1; rfp < NumPorts; rfp++) begin : gen_rx_fork_passthrough_data
    assign net_rxd[rfp*8 +: 8] = wire_rxd[rfp*8 +: 8];
    assign net_rxl[rfp] = wire_rxl[rfp];
  end
  for (genvar rp = 1; rp < NumPorts; rp++) begin : gen_rx_passthrough
    assign net_rxv[rp] = wire_rxv[rp];
    assign wire_rxr[rp] = net_rxr[rp];
  end

  g6lc_net_port_mem_arb #(
    .NumPorts(NumPorts)
  ) i_port_mem_arb (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .req_valid_i(net_mrv), .req_ready_o(net_mrr), .req_write_i(net_mrw),
    .addr_i(net_ma), .len_i(net_ml), .wdata_i(net_mwd), .wstrb_i(net_mws),
    .rsp_valid_o(net_msrv), .rsp_data_o(net_mrd),
    .mem_req_valid_o(arb_mrv), .mem_req_ready_i(arb_mrr), .mem_req_write_o(arb_mrw),
    .mem_addr_o(arb_ma), .mem_len_o(arb_ml), .mem_wdata_o(arb_mwd), .mem_wstrb_o(arb_mws),
    .mem_rsp_valid_i(arb_msrv), .mem_rdata_i(arb_mrd)
  );

  g6lc_net_dma64 i_net_dma64 (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .mem_req_valid_i(arb_mrv), .mem_req_ready_o(arb_mrr),
    .mem_req_write_i(arb_mrw), .mem_addr_i(arb_ma), .mem_len_i(arb_ml),
    .mem_wdata_i(arb_mwd), .mem_wstrb_i(arb_mws),
    .mem_rsp_valid_o(arb_msrv), .mem_rdata_o(arb_mrd),
    .dma_req_o(nd_req), .dma_gnt_i(nd_gnt), .dma_we_o(nd_we),
    .dma_addr_o(nd_addr), .dma_wdata_o(nd_wdata), .dma_be_o(nd_be),
    .dma_rvalid_i(nd_rvalid), .dma_rdata_i(nd_rdata), .dma_err_i(nd_err)
  );

  // Device-write invalidations are exported to the shared cluster CMO
  // sideband so cached CPU copies cannot survive device writes.
  g6lc_storamic_dma_axi #(
    .IdWidth(g6lc_axi::IdWidth), .DmaId('0), .InvalEn(CacheInvalEn),
    .axi_req_t(g6lc_axi::req_t), .axi_resp_t(g6lc_axi::resp_t)
  ) i_net_dma_axi (
    .clk_i(clk_i), .rst_ni(rst_ni), .inflight_o(),
    .dma_req_i(nd_req), .dma_gnt_o(nd_gnt), .dma_we_i(nd_we),
    .dma_addr_i(nd_addr), .dma_wdata_i(nd_wdata), .dma_be_i(nd_be),
    .dma_rvalid_o(nd_rvalid), .dma_rdata_o(nd_rdata), .dma_err_o(nd_err),
    .up_req_i(net_up_req), .up_resp_o(net_up_resp),
    .mst_req_o(dma_req_o), .mst_resp_i(dma_resp_i),
    .inval_valid_o(inval_valid_o), .inval_addr_o(inval_addr_o), .inval_ready_i(inval_ready_i), .inval_done_i(inval_done_i)
  );

  always_comb begin
    irqs_o = net_irq;
  end
  assign legacy_irq_o = legacy_irq;

endmodule
