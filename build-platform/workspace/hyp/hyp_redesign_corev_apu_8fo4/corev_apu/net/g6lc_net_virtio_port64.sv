// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Integrated one-port virtio-net correctness leaf: modern virtio-mmio
// transport, split-queue RX/TX engines, shared memory arbitration, CRC, and
// 64-bit Ethernet MAC framing/checking. This is the end-to-end contract
// against which wider DMA, SRAM, multiport and PHY adaptations are measured.

module g6lc_net_virtio_port64 #(
    parameter integer QueueDepth = 256,
    parameter [47:0] MacAddress = 48'h02_00_00_00_00_01,
    parameter [63:0] DeviceFeatures = 64'h8000_0101_0001_002b,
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
    output logic        rx_used_event_o,
    output logic        tx_used_event_o,

    output logic        mem_req_valid_o,
    input  logic        mem_req_ready_i,
    output logic        mem_req_write_o,
    output logic [63:0] mem_addr_o,
    output logic [2:0]  mem_len_o,
    output logic [63:0] mem_wdata_o,
    output logic [7:0]  mem_wstrb_o,
    input  logic        mem_rsp_valid_i,
    input  logic [63:0] mem_rdata_i,

    output logic        eth_tx_valid_o,
    input  logic        eth_tx_ready_i,
    output logic [63:0] eth_tx_data_o,
    output logic [3:0]  eth_tx_len_o,
    output logic        eth_tx_sof_o,
    output logic        eth_tx_eof_o,

    input  logic        eth_rx_valid_i,
    output logic        eth_rx_ready_o,
    input  logic [63:0] eth_rx_data_i,
    input  logic [3:0]  eth_rx_len_i,
    input  logic        eth_rx_sof_i,
    input  logic        eth_rx_eof_i
);

  logic [127:0] vq_desc, vq_avail, vq_used;
  logic [31:0]  vq_num;
  logic [1:0]   vq_ready, queue_enable, notify_pending, notify_clear, used_event;
  logic         reset_pulse;
  logic         tx_csum_en, rx_csum_en;
  logic [31:0]  debug_status;

  logic rx_mrv, rx_mrr, rx_mrw, rx_msrv;
  logic [63:0] rx_ma, rx_mwd, rx_mrd;
  logic [2:0] rx_ml;
  logic [7:0] rx_mws;
  logic rx_nc, rx_ue, rx_busy, rx_fault, rx_drop;

  logic tx_mrv, tx_mrr, tx_mrw, tx_msrv;
  logic [63:0] tx_ma, tx_mwd, tx_mrd;
  logic [2:0] tx_ml;
  logic [7:0] tx_mws;
  logic tx_nc, tx_ue, tx_busy, tx_fault;

  logic txq_valid, txq_ready, txq_last;
  logic [7:0] txq_data;
  logic [63:0] txq_data64;
  logic [3:0] txq_len;
  logic rx_frame_valid, rx_frame_ready, rx_frame_last, rx_frame_error;
  logic [63:0] rx_frame_data;
  logic [3:0] rx_frame_len;

  g6lc_net_virtio_mmio #(
    .NumQueues(2), .QueueDepth(QueueDepth), .MacAddress(MacAddress),
    .DeviceFeatures(DeviceFeatures),
    .SpeedMbps(SpeedMbps), .Mtu(Mtu)
  ) u_mmio (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i),
    .req_i(req_i), .we_i(we_i), .addr_i(addr_i), .wdata_i(wdata_i), .wstrb_i(wstrb_i),
    .rdata_o(rdata_o), .rvalid_o(rvalid_o), .error_o(error_o), .irq_o(irq_o),
    .vq_desc_o(vq_desc), .vq_avail_o(vq_avail), .vq_used_o(vq_used),
    .vq_num_o(vq_num), .vq_ready_o(vq_ready), .queue_enable_o(queue_enable),
    .notify_pending_o(notify_pending), .notify_clear_i(notify_clear),
    .reset_pulse_o(reset_pulse), .tx_csum_en_o(tx_csum_en), .rx_csum_en_o(rx_csum_en),
    .used_event_i(used_event), .config_event_i(1'b0),
    .debug_status_o(debug_status)
  );

  assign notify_clear = {tx_nc, rx_nc};
  assign used_event = {tx_ue, rx_ue};
  assign rx_used_event_o = rx_ue;
  assign tx_used_event_o = tx_ue;

  // Orphaned-response drain guard across queue/device reset: track outstanding
  // DMA requests per queue; any requests still in flight when queue_enable drops
  // are drained and swallowed before a re-enabled queue can issue or receive.
  logic [3:0] rx_inflight_q, rx_drain_q, tx_inflight_q, tx_drain_q;
  wire rx_draining  = (rx_drain_q != 4'd0);
  wire tx_draining  = (tx_drain_q != 4'd0);
  wire rx_mrv_arb   = rx_mrv && !rx_draining;
  wire rx_mrr_q     = rx_mrr && !rx_draining;
  wire rx_msrv_q    = rx_msrv && !rx_draining;
  wire tx_mrv_arb   = tx_mrv && !tx_draining;
  wire tx_mrr_q     = tx_mrr && !tx_draining;
  wire tx_msrv_q    = tx_msrv && !tx_draining;
  wire rx_req_acc   = rx_mrv_arb && rx_mrr;
  wire tx_req_acc   = tx_mrv_arb && tx_mrr;

  // Separate combinational next-inflight wires (eliminates 68.0 FO4 blocking-local
  // chained +1/-1 inside always_ff) and isolate RX vs TX drain domains (H-PT1/H-RL3).
  wire [3:0] rx_inf_n = ( rx_req_acc && !rx_msrv) ? (rx_inflight_q + 4'd1) :
                        (!rx_req_acc &&  rx_msrv) ? (rx_inflight_q - 4'd1) : rx_inflight_q;
  wire [3:0] tx_inf_n = ( tx_req_acc && !tx_msrv) ? (tx_inflight_q + 4'd1) :
                        (!tx_req_acc &&  tx_msrv) ? (tx_inflight_q - 4'd1) : tx_inflight_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rx_orphan_drain
    if (!rst_ni) begin
      rx_inflight_q <= 4'd0;
      rx_drain_q    <= 4'd0;
    end else begin
      rx_inflight_q <= rx_inf_n;
      if (!queue_enable[0])            rx_drain_q <= rx_inf_n;
      else if (rx_draining && rx_msrv) rx_drain_q <= rx_drain_q - 4'd1;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_tx_orphan_drain
    if (!rst_ni) begin
      tx_inflight_q <= 4'd0;
      tx_drain_q    <= 4'd0;
    end else begin
      tx_inflight_q <= tx_inf_n;
      if (!queue_enable[1])            tx_drain_q <= tx_inf_n;
      else if (tx_draining && tx_msrv) tx_drain_q <= tx_drain_q - 4'd1;
    end
  end

  g6lc_net_rxq #(.ChecksumEn(DeviceFeatures[1])) u_rxq (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .enable_i(queue_enable[0]), .checksum_en_i(rx_csum_en), .notify_i(notify_pending[0]), .notify_clear_o(rx_nc),
    .desc_base_i(vq_desc[63:0]), .avail_base_i(vq_avail[63:0]), .used_base_i(vq_used[63:0]),
    .queue_num_i(vq_num[15:0]),
    .mem_req_valid_o(rx_mrv), .mem_req_ready_i(rx_mrr_q), .mem_req_write_o(rx_mrw),
    .mem_addr_o(rx_ma), .mem_len_o(rx_ml), .mem_wdata_o(rx_mwd), .mem_wstrb_o(rx_mws),
    .mem_rsp_valid_i(rx_msrv_q), .mem_rdata_i(rx_mrd),
    .rx_valid_i(rx_frame_valid), .rx_ready_o(rx_frame_ready), .rx_data_i(rx_frame_data),
    .rx_len_i(rx_frame_len), .rx_last_i(rx_frame_last), .rx_error_i(rx_frame_error),
    .used_event_o(rx_ue), .last_avail_o(), .busy_o(rx_busy), .fault_o(rx_fault),
    .packet_dropped_o(rx_drop)
  );

  g6lc_net_txq #(.WideOutput(1'b1), .ChecksumEn(DeviceFeatures[0])) u_txq (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .enable_i(queue_enable[1]), .checksum_en_i(tx_csum_en), .notify_i(notify_pending[1]), .notify_clear_o(tx_nc),
    .desc_base_i(vq_desc[127:64]), .avail_base_i(vq_avail[127:64]), .used_base_i(vq_used[127:64]),
    .queue_num_i(vq_num[31:16]),
    .mem_req_valid_o(tx_mrv), .mem_req_ready_i(tx_mrr_q), .mem_req_write_o(tx_mrw),
    .mem_addr_o(tx_ma), .mem_len_o(tx_ml), .mem_wdata_o(tx_mwd), .mem_wstrb_o(tx_mws),
    .mem_rsp_valid_i(tx_msrv_q), .mem_rdata_i(tx_mrd),
    .frame_valid_o(txq_valid), .frame_ready_i(txq_ready), .frame_data_o(txq_data), .frame8_data_o(txq_data64), .frame8_len_o(txq_len), .frame_last_o(txq_last),
    .used_event_o(tx_ue), .last_avail_o(), .busy_o(tx_busy), .fault_o(tx_fault)
  );

  g6lc_net_mem_arb u_mem_arb (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .a_req_valid_i(rx_mrv_arb), .a_req_ready_o(rx_mrr), .a_req_write_i(rx_mrw),
    .a_addr_i(rx_ma), .a_len_i(rx_ml), .a_wdata_i(rx_mwd), .a_wstrb_i(rx_mws),
    .a_rsp_valid_o(rx_msrv), .a_rsp_data_o(rx_mrd),
    .b_req_valid_i(tx_mrv_arb), .b_req_ready_o(tx_mrr), .b_req_write_i(tx_mrw),
    .b_addr_i(tx_ma), .b_len_i(tx_ml), .b_wdata_i(tx_mwd), .b_wstrb_i(tx_mws),
    .b_rsp_valid_o(tx_msrv), .b_rsp_data_o(tx_mrd),
    .mem_req_valid_o(mem_req_valid_o), .mem_req_ready_i(mem_req_ready_i),
    .mem_req_write_o(mem_req_write_o), .mem_addr_o(mem_addr_o), .mem_len_o(mem_len_o),
    .mem_wdata_o(mem_wdata_o), .mem_wstrb_o(mem_wstrb_o),
    .mem_rsp_valid_i(mem_rsp_valid_i), .mem_rdata_i(mem_rdata_i)
  );

  g6lc_net_mac_tx64 #(.IfgBeats(0)) u_mac_tx (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .s_valid_i(txq_valid), .s_ready_o(txq_ready), .s_data_i(txq_data64),
    .s_len_i(txq_len), .s_last_i(txq_last),
    .m_valid_o(eth_tx_valid_o), .m_ready_i(eth_tx_ready_i), .m_data_o(eth_tx_data_o),
    .m_len_o(eth_tx_len_o), .m_sof_o(eth_tx_sof_o), .m_eof_o(eth_tx_eof_o),
    .protocol_error_o()
  );

  g6lc_net_mac_rx64 u_mac_rx (
    .clk_i(clk_i), .rst_ni(rst_ni),
    .s_valid_i(eth_rx_valid_i), .s_ready_o(eth_rx_ready_o), .s_data_i(eth_rx_data_i),
    .s_len_i(eth_rx_len_i), .s_sof_i(eth_rx_sof_i), .s_eof_i(eth_rx_eof_i),
    .m_valid_o(rx_frame_valid), .m_ready_i(rx_frame_ready), .m_data_o(rx_frame_data),
    .m_len_o(rx_frame_len), .m_last_o(rx_frame_last), .m_error_o(rx_frame_error),
    .protocol_error_o()
  );

  logic unused;
  assign unused = reset_pulse | (|debug_status) | (|vq_ready) | rx_busy | tx_busy |
                  rx_fault | tx_fault | rx_drop | (|rx_frame_len) | (|txq_data);

endmodule
