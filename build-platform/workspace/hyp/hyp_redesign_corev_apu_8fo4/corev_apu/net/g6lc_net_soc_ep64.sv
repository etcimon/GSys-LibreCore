// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// hyp8 SoC endpoint wrapper for the first-party G6LC virtio-net controller.
// This wrapper is package-typed for the hyp8 fabric: one AXI slave window at
// the legacy Ethernet aperture and one dedicated AXI DMA master port.

module g6lc_net_soc_ep64 #(
  parameter int unsigned NumPorts = 1,
  parameter int unsigned QueueDepth = 256,
  parameter int unsigned SpeedMbps = 1000,
  // Packed per-port Mbit/s table; entry zero inherits scalar SpeedMbps.
  parameter [255:0]      PortSpeedMbps = 256'h0,
  parameter [63:0]    DeviceFeatures = 64'h8000_0101_0001_002b,
  parameter bit          CacheInvalEn = 1'b1,
  parameter int unsigned PhyMode = 0,
  parameter int unsigned InvalLineBytes = 16,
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
  // External aligned wide-wire PHY/packet-reactor seam. TX is always observable;
  // RX inputs are used when LoopbackEn=0. The stream carries Ethernet wire
  // octets including preamble/FCS, one to eight octets per valid/ready beat.
  output logic [NumPorts-1:0]     eth_tx_valid_o,
  input  logic [NumPorts-1:0]     eth_tx_ready_i,
  output logic [NumPorts*64-1:0]  eth_tx_data_o,
  output logic [NumPorts*4-1:0]   eth_tx_len_o,
  output logic [NumPorts-1:0]     eth_tx_sof_o,
  output logic [NumPorts-1:0]     eth_tx_eof_o,
  input  logic [NumPorts-1:0]     eth_rx_valid_i,
  output logic [NumPorts-1:0]     eth_rx_ready_o,
  input  logic [NumPorts*64-1:0]  eth_rx_data_i,
  input  logic [NumPorts*4-1:0]   eth_rx_len_i,
  input  logic [NumPorts-1:0]     eth_rx_sof_i,
  input  logic [NumPorts-1:0]     eth_rx_eof_i,
  output logic [NumPorts-1:0]     irqs_o
);

  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;
  logic native_sel;
  logic [31:0] switch_rdata, native_rdata;
  logic switch_error, native_error;
  logic [NumPorts-1:0] net_irq;
  logic [NumPorts-1:0] net_mrv, net_mrr, net_mrw, net_msrv;
  logic [NumPorts*64-1:0] net_ma;
  logic [NumPorts*3-1:0] net_ml;
  logic [NumPorts*64-1:0] net_mwd;
  logic [NumPorts*8-1:0] net_mws;
  logic [NumPorts*64-1:0] net_mrd;
  logic [NumPorts-1:0] net_txv, net_txr, net_txs, net_txe, net_rxv, net_rxr;
  logic [NumPorts*64-1:0] net_txd, net_rxd;
  logic [NumPorts*4-1:0] net_txlen, net_rxlen;
  logic [NumPorts-1:0] net_rxs, net_rxe;
  logic [NumPorts-1:0] net_rx_used_event, net_tx_used_event;

  logic arb_mrv, arb_mrr, arb_mrw, arb_msrv;
  logic [63:0] arb_ma, arb_mwd, arb_mrd;
  logic [2:0] arb_ml;
  logic [7:0] arb_mws;
  logic nd_req, nd_gnt, nd_we, nd_rvalid, nd_err;
  logic [63:0] nd_addr, nd_wdata, nd_rdata;
  logic [7:0] nd_be;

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

  g6lc_net_virtio_switch64 #(
    .NumPorts(NumPorts), .QueueDepth(QueueDepth), .SpeedMbps(SpeedMbps),
    .PortSpeedMbps(PortSpeedMbps), .Mtu(Mtu),
    .DeviceFeatures(DeviceFeatures), .MacBase(MacBase)
  ) i_g6lc_net (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i),
    .req_i(net_reg_req && !native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(switch_rdata),
    .rvalid_o(), .error_o(switch_error), .irq_o(net_irq),
    .rx_used_event_o(net_rx_used_event), .tx_used_event_o(net_tx_used_event),
    .mem_req_valid_o(net_mrv), .mem_req_ready_i(net_mrr), .mem_req_write_o(net_mrw),
    .mem_addr_o(net_ma), .mem_len_o(net_ml), .mem_wdata_o(net_mwd), .mem_wstrb_o(net_mws),
    .mem_rsp_valid_i(net_msrv), .mem_rdata_i(net_mrd),
    .eth_tx_valid_o(net_txv), .eth_tx_ready_i(net_txr), .eth_tx_data_o(net_txd),
    .eth_tx_len_o(net_txlen), .eth_tx_sof_o(net_txs), .eth_tx_eof_o(net_txe),
    .eth_rx_valid_i(net_rxv), .eth_rx_ready_o(net_rxr), .eth_rx_data_i(net_rxd),
    .eth_rx_len_i(net_rxlen), .eth_rx_sof_i(net_rxs), .eth_rx_eof_i(net_rxe)
  );

  assign native_sel = net_reg_addr[15:12] == 4'hf;
  assign net_reg_rdata = native_sel ? native_rdata : switch_rdata;
  assign net_reg_error = native_sel ? native_error : switch_error;

  // Native G6LC personality: capability/status diagnostics plus non-invasive
  // wire counters. It is deliberately independent of the stock virtio path.
  g6lc_net_native_regs #(
    .NumPorts(NumPorts), .DataWidth(64), .PhyMode(PhyMode), .QueueDepth(QueueDepth),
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
    .tx_beat_valid_i(net_txv & net_txr), .tx_beat_bytes_i(net_txlen),
    .tx_frame_valid_i((net_txv & net_txr) & net_txe),
    .rx_beat_valid_i(net_rxv & net_rxr), .rx_beat_bytes_i(net_rxlen),
    .rx_frame_valid_i((net_rxv & net_rxr) & net_rxe),
    .tx_used_event_i(net_tx_used_event), .rx_used_event_i(net_rx_used_event)
  );

  assign eth_tx_valid_o = net_txv;
  assign eth_tx_data_o  = net_txd;
  assign eth_tx_len_o   = net_txlen;
  assign eth_tx_sof_o   = net_txs;
  assign eth_tx_eof_o   = net_txe;

  if (LoopbackEn) begin : gen_phy_loopback
    for (genvar p = 0; p < NumPorts; p++) begin : gen_port_loopback
      g6lc_net_loopback64 #(.DepthBeats(256)) i_loopback (
        .clk_i(clk_i), .rst_ni(rst_ni),
        .tx_valid_i(net_txv[p]), .tx_ready_o(net_txr[p]),
        .tx_data_i(net_txd[p*64 +: 64]), .tx_len_i(net_txlen[p*4 +: 4]),
        .tx_sof_i(net_txs[p]), .tx_eof_i(net_txe[p]),
        .rx_valid_o(net_rxv[p]), .rx_ready_i(net_rxr[p]),
        .rx_data_o(net_rxd[p*64 +: 64]), .rx_len_o(net_rxlen[p*4 +: 4]),
        .rx_sof_o(net_rxs[p]), .rx_eof_o(net_rxe[p])
      );
    end
    // External RX is intentionally inactive in simulation loopback mode.
    assign eth_rx_ready_o = '0;
  end else begin : gen_external_phy
    // Production seam: no implicit wire loopback or TX sink. A board PHY,
    // PCS adapter, or packet reactor must consume TX and supply RX.
    assign net_txr = eth_tx_ready_i;
    assign net_rxv = eth_rx_valid_i;
    assign net_rxd = eth_rx_data_i;
    assign net_rxlen = eth_rx_len_i;
    assign net_rxs = eth_rx_sof_i;
    assign net_rxe = eth_rx_eof_i;
    assign eth_rx_ready_o = net_rxr;
  end

  g6lc_net_port_mem_arb #(
    .NumPorts(NumPorts), .OutPipeEn(1'b1)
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
  g6lc_net_dma_axi #(
    .IdWidth(g6lc_axi::IdWidth), .DmaId('0), .InvalEn(CacheInvalEn), .InvalLineBytes(InvalLineBytes),
    .axi_req_t(g6lc_axi::req_t), .axi_resp_t(g6lc_axi::resp_t)
  ) i_net_dma_axi (
    .clk_i(clk_i), .rst_ni(rst_ni), .inflight_o(),
    .dma_req_i(nd_req), .dma_gnt_o(nd_gnt), .dma_we_i(nd_we),
    .dma_addr_i(nd_addr), .dma_wdata_i(nd_wdata), .dma_be_i(nd_be),
    .dma_rvalid_o(nd_rvalid), .dma_rdata_o(nd_rdata), .dma_err_o(nd_err),
    .mst_req_o(dma_req_o), .mst_resp_i(dma_resp_i),
    .inval_valid_o(inval_valid_o), .inval_addr_o(inval_addr_o), .inval_ready_i(inval_ready_i), .inval_done_i(inval_done_i)
  );

  assign irqs_o = net_irq;

endmodule
