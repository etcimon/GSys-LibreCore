from pathlib import Path

def edit_crlf(path, ops):
    p=Path(path)
    raw=p.read_bytes()
    text=raw.decode('utf-8').replace('\r\n','\n')
    for old,new,name in ops:
        if old not in text:
            raise SystemExit(f'{path}: missing {name}')
        text=text.replace(old,new,1)
    p.write_bytes(text.replace('\n','\r\n').encode('utf-8'))
    print('updated',path)

soc='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv'
ops=[]
ops.append(('''  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_dv_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_er_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_overflow_o,
  // exported DRAM AXI slave port (off-chip memory controller attaches)
''','''  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_dv_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_er_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_gmii_rx_overflow_o,
  // Per-port lane-zero-aligned XGMII physical interface, enabled only for
  // NetDataWidth=64 with NetPhyMode=2. TX/RX clock inputs are independent so
  // board/PCS clocking remains explicit; both directions are CDC-crossed.
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_clk_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_clk_i,
  output logic [G6LCCfg.NetNumPorts*64-1:0] net_xgmii_txd_o,
  output logic [G6LCCfg.NetNumPorts*8-1:0]  net_xgmii_txc_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_underflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_tx_protocol_error_o,
  input  logic [G6LCCfg.NetNumPorts*64-1:0] net_xgmii_rxd_i,
  input  logic [G6LCCfg.NetNumPorts*8-1:0]  net_xgmii_rxc_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_protocol_error_o,
  // exported DRAM AXI slave port (off-chip memory controller attaches)
''','xgmii ports'))
ops.append(('''  logic [G6LCCfg.NetNumPorts-1:0] net_gmii_tx_rst_n, net_gmii_rx_rst_n;
''','''  logic [G6LCCfg.NetNumPorts-1:0] net_gmii_tx_rst_n, net_gmii_rx_rst_n;
  logic [G6LCCfg.NetNumPorts-1:0] net_xgmii_tx_rst_n, net_xgmii_rx_rst_n;
''','xgmii resets'))
ops.append(('''      assign net_ep_rx_len = '0;
      assign net_ep_rx_sof = '0;
      assign net_phy_rx_ready_o = '0;
    end else begin : gen_net_stream_phy
      assign net_ep_tx_ready = net_phy_tx_ready_i;
      assign net_ep_rx_valid = net_phy_rx_valid_i;
      assign net_ep_rx_data  = net_phy_rx_data_i;
      assign net_ep_rx_len   = net_phy_rx_len_i;
      assign net_ep_rx_sof   = net_phy_rx_sof_i;
      assign net_ep_rx_last  = net_phy_rx_last_i;
      assign net_phy_rx_ready_o = net_ep_rx_ready;
      assign net_gmii_txd_o = '0;
      assign net_gmii_tx_en_o = '0;
      assign net_gmii_tx_er_o = '0;
      assign net_gmii_tx_underflow_o = '0;
      assign net_gmii_rx_overflow_o = '0;
    end
''','''      assign net_ep_rx_len = '0;
      assign net_ep_rx_sof = '0;
      assign net_phy_rx_ready_o = '0;
      assign net_xgmii_txd_o = '0;
      assign net_xgmii_txc_o = '0;
      assign net_xgmii_tx_underflow_o = '0;
      assign net_xgmii_tx_protocol_error_o = '0;
      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
    end else if (NetPhyMode == 2) begin : gen_net_xgmii_phy
      if (NetDataWidth == 64) begin : gen_xgmii_wide
        for (genvar xgmii_port = 0; xgmii_port < G6LCCfg.NetNumPorts; xgmii_port++) begin : gen_xgmii_port
          rstgen i_net_xgmii_tx_rstgen (
            .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_tx_rst_n[xgmii_port]), .init_no()
          );
          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          g6lc_net_xgmii_tx #(
            .LogDepth(7), .WatermarkBeats(4), .IfgBeats(2)
          ) i_net_xgmii_tx (
            .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
            .s_valid_i(net_ep_tx_valid[xgmii_port]), .s_ready_o(net_ep_tx_ready[xgmii_port]),
            .s_data_i(net_ep_tx_data[xgmii_port*64 +: 64]),
            .s_len_i(net_ep_tx_len[xgmii_port*4 +: 4]),
            .s_sof_i(net_ep_tx_sof[xgmii_port]), .s_eof_i(net_ep_tx_eof[xgmii_port]),
            .xgmii_clk_i(net_xgmii_tx_clk_i[xgmii_port]), .xgmii_rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
            .xgmii_txd_o(net_xgmii_txd_o[xgmii_port*64 +: 64]),
            .xgmii_txc_o(net_xgmii_txc_o[xgmii_port*8 +: 8]),
            .underflow_o(net_xgmii_tx_underflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_tx_protocol_error_o[xgmii_port]), .level_o()
          );

          g6lc_net_xgmii_rx #(
            // Hold at least one maximum MTU-class wire frame across CDC/backpressure.
            .LogDepth(9)
          ) i_net_xgmii_rx (
            .xgmii_clk_i(net_xgmii_rx_clk_i[xgmii_port]), .xgmii_rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
            .xgmii_rxd_i(net_xgmii_rxd_i[xgmii_port*64 +: 64]),
            .xgmii_rxc_i(net_xgmii_rxc_i[xgmii_port*8 +: 8]),
            .sys_clk_i(clk_uncore_i), .sys_rst_ni(ndmreset_n),
            .m_valid_o(net_ep_rx_valid[xgmii_port]), .m_ready_i(net_ep_rx_ready[xgmii_port]),
            .m_data_o(net_ep_rx_data[xgmii_port*64 +: 64]),
            .m_len_o(net_ep_rx_len[xgmii_port*4 +: 4]),
            .m_sof_o(net_ep_rx_sof[xgmii_port]), .m_eof_o(net_ep_rx_last[xgmii_port]),
            .overflow_o(net_xgmii_rx_overflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_rx_protocol_error_o[xgmii_port]), .level_o()
          );
        end
      end else begin : gen_xgmii_width_invalid
        assign net_ep_tx_ready = '0;
        assign net_ep_rx_valid = '0;
        assign net_ep_rx_data = '0;
        assign net_ep_rx_len = '0;
        assign net_ep_rx_sof = '0;
        assign net_ep_rx_last = '0;
        assign net_xgmii_txd_o = '0;
        assign net_xgmii_txc_o = '0;
        assign net_xgmii_tx_underflow_o = '0;
        assign net_xgmii_tx_protocol_error_o = '0;
        assign net_xgmii_rx_overflow_o = '0;
        assign net_xgmii_rx_protocol_error_o = '0;
      end
      assign net_phy_rx_ready_o = '0;
      assign net_gmii_txd_o = '0;
      assign net_gmii_tx_en_o = '0;
      assign net_gmii_tx_er_o = '0;
      assign net_gmii_tx_underflow_o = '0;
      assign net_gmii_rx_overflow_o = '0;
    end else begin : gen_net_stream_phy
      assign net_ep_tx_ready = net_phy_tx_ready_i;
      assign net_ep_rx_valid = net_phy_rx_valid_i;
      assign net_ep_rx_data  = net_phy_rx_data_i;
      assign net_ep_rx_len   = net_phy_rx_len_i;
      assign net_ep_rx_sof   = net_phy_rx_sof_i;
      assign net_ep_rx_last  = net_phy_rx_last_i;
      assign net_phy_rx_ready_o = net_ep_rx_ready;
      assign net_gmii_txd_o = '0;
      assign net_gmii_tx_en_o = '0;
      assign net_gmii_tx_er_o = '0;
      assign net_gmii_tx_underflow_o = '0;
      assign net_gmii_rx_overflow_o = '0;
      assign net_xgmii_txd_o = '0;
      assign net_xgmii_txc_o = '0;
      assign net_xgmii_tx_underflow_o = '0;
      assign net_xgmii_tx_protocol_error_o = '0;
      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
    end
''','xgmii generate'))
ops.append(('''    assign net_gmii_tx_underflow_o = '0;
    assign net_gmii_rx_overflow_o = '0;
    assign net_irqs = '0;
''','''    assign net_gmii_tx_underflow_o = '0;
    assign net_gmii_rx_overflow_o = '0;
    assign net_xgmii_txd_o = '0;
    assign net_xgmii_txc_o = '0;
    assign net_xgmii_tx_underflow_o = '0;
    assign net_xgmii_tx_protocol_error_o = '0;
    assign net_xgmii_rx_overflow_o = '0;
    assign net_xgmii_rx_protocol_error_o = '0;
    assign net_irqs = '0;
''','no-net tieoffs'))
ops.append(('''    if ((NetDataWidth == 64) && (NetPhyMode == 1)) begin
      $fatal(1, "G6LC_NET_WIDE_GMII_UNSUPPORTED");
    end
''','''    if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2)) begin
      $fatal(1, "G6LC_NET_PHY_
