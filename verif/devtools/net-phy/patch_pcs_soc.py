from pathlib import Path
p = Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
s = p.read_text()

def rep(old, new, count=1):
    global s
    if old not in s:
        raise SystemExit('needle missing: ' + old[:100].replace('\n', '\\n'))
    s = s.replace(old, new, count)

rep('''  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_protocol_error_o,
''', '''  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_xgmii_rx_protocol_error_o,
  output logic [G6LCCfg.NetNumPorts*64-1:0] net_pcs_tx_data_o,
  output logic [G6LCCfg.NetNumPorts*2-1:0]  net_pcs_tx_hdr_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_tx_bad_block_o,
  input  logic [G6LCCfg.NetNumPorts*64-1:0] net_pcs_rx_data_i,
  input  logic [G6LCCfg.NetNumPorts*2-1:0]  net_pcs_rx_hdr_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_bad_block_o,
''')

rep('if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2)) begin',
    'if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2) && (NetPhyMode != 3)) begin')
rep('if ((NetDataWidth == 8) && (NetPhyMode == 2)) begin',
    'if ((NetDataWidth == 8) && ((NetPhyMode == 2) || (NetPhyMode == 3))) begin')
rep('    end else if (NetPhyMode == 2) begin : gen_net_xgmii_phy',
    '    end else if ((NetPhyMode == 2) || (NetPhyMode == 3)) begin : gen_net_xgmii_phy')

rep('''      if (NetDataWidth == 64) begin : gen_xgmii_wide
        for (genvar xgmii_port = 0; xgmii_port < G6LCCfg.NetNumPorts; xgmii_port++) begin : gen_xgmii_port
''', '''      if (NetDataWidth == 64) begin : gen_xgmii_wide
        logic [G6LCCfg.NetNumPorts*64-1:0] xgmii_txd_int, xgmii_rxd_int;
        logic [G6LCCfg.NetNumPorts*8-1:0]  xgmii_txc_int, xgmii_rxc_int;

        for (genvar xgmii_port = 0; xgmii_port < G6LCCfg.NetNumPorts; xgmii_port++) begin : gen_xgmii_port
''')

rep('.xgmii_txd_o(net_xgmii_txd_o[xgmii_port*64 +: 64]),',
    '.xgmii_txd_o(xgmii_txd_int[xgmii_port*64 +: 64]),')
rep('.xgmii_txc_o(net_xgmii_txc_o[xgmii_port*8 +: 8]),',
    '.xgmii_txc_o(xgmii_txc_int[xgmii_port*8 +: 8]),')
rep('.xgmii_rxd_i(net_xgmii_rxd_i[xgmii_port*64 +: 64]),',
    '.xgmii_rxd_i(xgmii_rxd_int[xgmii_port*64 +: 64]),')
rep('.xgmii_rxc_i(net_xgmii_rxc_i[xgmii_port*8 +: 8]),',
    '.xgmii_rxc_i(xgmii_rxc_int[xgmii_port*8 +: 8]),')

rep('''            .overflow_o(net_xgmii_rx_overflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_rx_protocol_error_o[xgmii_port]), .level_o()
          );
        end
''', '''            .overflow_o(net_xgmii_rx_overflow_o[xgmii_port]),
            .protocol_error_o(net_xgmii_rx_protocol_error_o[xgmii_port]), .level_o()
          );

          if (NetPhyMode == 2) begin : gen_xgmii_pins
            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = xgmii_txd_int[xgmii_port*64 +: 64];
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = xgmii_txc_int[xgmii_port*8 +: 8];
            assign xgmii_rxd_int[xgmii_port*64 +: 64] = net_xgmii_rxd_i[xgmii_port*64 +: 64];
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = net_xgmii_rxc_i[xgmii_port*8 +: 8];
            assign net_pcs_tx_data_o[xgmii_port*64 +: 64] = '0;
            assign net_pcs_tx_hdr_o[xgmii_port*2 +: 2] = '0;
            assign net_pcs_tx_bad_block_o[xgmii_port] = 1'b0;
            assign net_pcs_rx_bad_block_o[xgmii_port] = 1'b0;
          end else begin : gen_pcs_pins
            logic [63:0] pcs_rx_xgmii_data;
            logic [7:0]  pcs_rx_xgmii_ctrl;

            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = '0;
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = '0;

            g6lc_net_pcs64_tx i_net_pcs_tx (
              .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .xgmii_txd_i(xgmii_txd_int[xgmii_port*64 +: 64]),
              .xgmii_txc_i(xgmii_txc_int[xgmii_port*8 +: 8]),
              .encoded_data_o(net_pcs_tx_data_o[xgmii_port*64 +: 64]),
              .encoded_hdr_o(net_pcs_tx_hdr_o[xgmii_port*2 +: 2]),
              .bad_block_o(net_pcs_tx_bad_block_o[xgmii_port])
            );

            g6lc_net_pcs64_rx i_net_pcs_rx (
              .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .encoded_data_i(net_pcs_rx_data_i[xgmii_port*64 +: 64]),
              .encoded_hdr_i(net_pcs_rx_hdr_i[xgmii_port*2 +: 2]),
              .xgmii_rxd_o(pcs_rx_xgmii_data), .xgmii_rxc_o(pcs_rx_xgmii_ctrl),
              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port])
            );

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end
        end
''')

rep('''        assign net_xgmii_rx_overflow_o = '0;
        assign net_xgmii_rx_protocol_error_o = '0;
      end
      assign net_phy_rx_ready_o = '0;
''', '''        assign net_xgmii_rx_overflow_o = '0;
        assign net_xgmii_rx_protocol_error_o = '0;
        assign net_pcs_tx_data_o = '0;
        assign net_pcs_tx_hdr_o = '0;
        assign net_pcs_tx_bad_block_o = '0;
        assign net_pcs_rx_bad_block_o = '0;
      end
      assign net_phy_rx_ready_o = '0;
''')

rep('''      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
    end else if ((NetPhyMode == 2) || (NetPhyMode == 3)) begin : gen_net_xgmii_phy
''', '''      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
      assign net_pcs_tx_data_o = '0;
      assign net_pcs_tx_hdr_o = '0;
      assign net_pcs_tx_bad_block_o = '0;
      assign net_pcs_rx_bad_block_o = '0;
    end else if ((NetPhyMode == 2) || (NetPhyMode == 3)) begin : gen_net_xgmii_phy
''')

rep('''      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
    end

    // The endpoint and DMA engine run in the uncore fabric domain''', '''      assign net_xgmii_rx_overflow_o = '0;
      assign net_xgmii_rx_protocol_error_o = '0;
      assign net_pcs_tx_data_o = '0;
      assign net_pcs_tx_hdr_o = '0;
      assign net_pcs_tx_bad_block_o = '0;
      assign net_pcs_rx_bad_block_o = '0;
    end

    // The endpoint and DMA engine run in the uncore fabric domain''')

rep('''    assign net_xgmii_rx_overflow_o = '0;
    assign net_xgmii_rx_protocol_error_o = '0;
''', '''    assign net_xgmii_rx_overflow_o = '0;
    assign net_xgmii_rx_protocol_error_o = '0;
    assign net_pcs_tx_data_o = '0;
    assign net_pcs_tx_hdr_o = '0;
    assign net_pcs_tx_bad_block_o = '0;
    assign net_pcs_rx_bad_block_o = '0;
''')

p.write_text(s)
print('pcs phy mode implementation patched')
