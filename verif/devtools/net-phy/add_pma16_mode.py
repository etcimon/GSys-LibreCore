from pathlib import Path

p = Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
s = p.read_text()

old = '''  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_bad_block_o,
  // exported DRAM AXI slave port (off-chip memory controller attaches)
'''
new = '''  output logic [G6LCCfg.NetNumPorts-1:0]   net_pcs_rx_bad_block_o,
  // NetPhyMode=4 SerDes-facing 16-bit PMA interface. The digital PCS owns the
  // Clause-49 gearbox; a hardened SerDes replacement owns serialization, CDR,
  // equalization and the high-speed electrical interface. PMA bit 0 is first
  // in serial time. Status outputs are in the corresponding receive block/XGMII
  // clock domain and must be synchronized by a system-management observer.
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_clk_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_clk_i,
  output logic [G6LCCfg.NetNumPorts*16-1:0] net_pma_tx_data_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_valid_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_tx_underflow_o,
  input  logic [G6LCCfg.NetNumPorts*16-1:0] net_pma_rx_data_i,
  input  logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_valid_i,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_bit_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_block_overflow_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_block_lock_o,
  output logic [G6LCCfg.NetNumPorts-1:0]   net_pma_rx_hi_ber_o,
  // exported DRAM AXI slave port (off-chip memory controller attaches)
'''
if old not in s:
    raise SystemExit('port needle missing')
s = s.replace(old, new, 1)

s = s.replace(
    'end else if ((NetPhyMode == 2) || (NetPhyMode == 3)) begin : gen_net_xgmii_phy',
    'end else if ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4)) begin : gen_net_xgmii_phy',
    1,
)

start = s.index('          if (NetPhyMode == 2) begin : gen_xgmii_pins')
end = s.index('        end\n      end else begin : gen_xgmii_width_invalid', start)
newblock = '''          if (NetPhyMode == 2) begin : gen_xgmii_pins
            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = xgmii_txd_int[xgmii_port*64 +: 64];
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = xgmii_txc_int[xgmii_port*8 +: 8];
            assign xgmii_rxd_int[xgmii_port*64 +: 64] = net_xgmii_rxd_i[xgmii_port*64 +: 64];
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = net_xgmii_rxc_i[xgmii_port*8 +: 8];
            assign net_pcs_tx_data_o[xgmii_port*64 +: 64] = '0;
            assign net_pcs_tx_hdr_o[xgmii_port*2 +: 2] = '0;
            assign net_pcs_tx_bad_block_o[xgmii_port] = 1'b0;
            assign net_pcs_rx_bad_block_o[xgmii_port] = 1'b0;
            assign net_pma_tx_data_o[xgmii_port*16 +: 16] = '0;
            assign net_pma_tx_valid_o[xgmii_port] = 1'b0;
            assign net_pma_tx_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_tx_underflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_bit_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_lock_o[xgmii_port] = 1'b0;
            assign net_pma_rx_hi_ber_o[xgmii_port] = 1'b0;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins
            logic [63:0] pcs_rx_xgmii_data;
            logic [7:0]  pcs_rx_xgmii_ctrl;

            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = '0;
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = '0;
            assign net_pma_tx_data_o[xgmii_port*16 +: 16] = '0;
            assign net_pma_tx_valid_o[xgmii_port] = 1'b0;
            assign net_pma_tx_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_tx_underflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_bit_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_overflow_o[xgmii_port] = 1'b0;
            assign net_pma_rx_block_lock_o[xgmii_port] = 1'b0;
            assign net_pma_rx_hi_ber_o[xgmii_port] = 1'b0;

            g6lc_net_pcs64_tx_channel i_net_pcs_tx_channel (
              .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .xgmii_txd_i(xgmii_txd_int[xgmii_port*64 +: 64]),
              .xgmii_txc_i(xgmii_txc_int[xgmii_port*8 +: 8]),
              .tx_data_o(net_pcs_tx_data_o[xgmii_port*64 +: 64]),
              .tx_hdr_o(net_pcs_tx_hdr_o[xgmii_port*2 +: 2]),
              .bad_block_o(net_pcs_tx_bad_block_o[xgmii_port])
            );

            g6lc_net_pcs64_rx_channel i_net_pcs_rx_channel (
              .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .rx_data_i(net_pcs_rx_data_i[xgmii_port*64 +: 64]),
              .rx_hdr_i(net_pcs_rx_hdr_i[xgmii_port*2 +: 2]), .rx_valid_i(1'b1),
              .xgmii_rxd_o(pcs_rx_xgmii_data), .xgmii_rxc_o(pcs_rx_xgmii_ctrl),
              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),
              .block_lock_o(), .slip_o(), .hi_ber_o(), .invalid_window_count_o()
            );

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end else begin : gen_pma16_pins
            logic [63:0] pcs_tx_data, pcs_rx_data, pcs_rx_xgmii_data;
            logic [1:0]  pcs_tx_hdr, pcs_rx_hdr;
            logic [7:0]  pcs_rx_xgmii_ctrl;
            logic        pcs_rx_valid;
            logic        pma_tx_rst_n, pma_rx_rst_n;

            assign net_xgmii_txd_o[xgmii_port*64 +: 64] = '0;
            assign net_xgmii_txc_o[xgmii_port*8 +: 8] = '0;
            assign net_pcs_tx_data_o[xgmii_port*64 +: 64] = '0;
            assign net_pcs_tx_hdr_o[xgmii_port*2 +: 2] = '0;

            rstgen i_net_pma_tx_rstgen (
              .clk_i(net_pma_tx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
              .test_mode_i(test_mode_i), .rst_no(pma_tx_rst_n), .init_no()
            );
            rstgen i_net_pma_rx_rstgen (
              .clk_i(net_pma_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
              .test_mode_i(test_mode_i), .rst_no(pma_rx_rst_n), .init_no()
            );

            g6lc_net_pcs64_tx_channel i_net_pcs_tx_channel (
              .clk_i(net_xgmii_tx_clk_i[xgmii_port]), .rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .xgmii_txd_i(xgmii_txd_int[xgmii_port*64 +: 64]),
              .xgmii_txc_i(xgmii_txc_int[xgmii_port*8 +: 8]),
              .tx_data_o(pcs_tx_data), .tx_hdr_o(pcs_tx_hdr),
              .bad_block_o(net_pcs_tx_bad_block_o[xgmii_port])
            );

            g6lc_net_pcs64_gearbox_tx i_net_pcs_gbx_tx (
              .blk_clk_i(net_xgmii_tx_clk_i[xgmii_port]), .blk_rst_ni(net_xgmii_tx_rst_n[xgmii_port]),
              .payload_i(pcs_tx_data), .hdr_i(pcs_tx_hdr), .valid_i(1'b1), .ready_o(),
              .overflow_o(net_pma_tx_overflow_o[xgmii_port]),
              .pma_clk_i(net_pma_tx_clk_i[xgmii_port]), .pma_rst_ni(pma_tx_rst_n),
              .pma_data_o(net_pma_tx_data_o[xgmii_port*16 +: 16]),
              .pma_valid_o(net_pma_tx_valid_o[xgmii_port]),
              .underflow_o(net_pma_tx_underflow_o[xgmii_port])
            );

            g6lc_net_pcs64_gearbox_rx i_net_pcs_gbx_rx (
              .pma_clk_i(net_pma_rx_clk_i[xgmii_port]), .pma_rst_ni(pma_rx_rst_n),
              .pma_data_i(net_pma_rx_data_i[xgmii_port*16 +: 16]),
              .pma_valid_i(net_pma_rx_valid_i[xgmii_port]),
              .bit_overflow_o(net_pma_rx_bit_overflow_o[xgmii_port]),
              .blk_clk_i(net_xgmii_rx_clk_i[xgmii_port]), .blk_rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .block_lock_o(net_pma_rx_block_lock_o[xgmii_port]),
              .payload_o(pcs_rx_data), .hdr_o(pcs_rx_hdr), .valid_o(pcs_rx_valid),
              .ready_i(1'b1), .block_overflow_o(net_pma_rx_block_overflow_o[xgmii_port])
            );

            g6lc_net_pcs64_rx_channel i_net_pcs_rx_channel (
              .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(net_xgmii_rx_rst_n[xgmii_port]),
              .rx_data_i(pcs_rx_data), .rx_hdr_i(pcs_rx_hdr), .rx_valid_i(pcs_rx_valid),
              .xgmii_rxd_o(pcs_rx_xgmii_data), .xgmii_rxc_o(pcs_rx_xgmii_ctrl),
              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),
              .block_lock_o(), .slip_o(), .hi_ber_o(net_pma_rx_hi_ber_o[xgmii_port]),
              .invalid_window_count_o()
            );

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end
'''
s = s[:start] + newblock + s[end:]

old_tie = '''      assign net_pcs_rx_bad_block_o = '0;
'''
new_tie = '''      assign net_pcs_rx_bad_block_o = '0;
      assign net_pma_tx_data_o = '0;
      assign net_pma_tx_valid_o = '0;
      assign net_pma_tx_overflow_o = '0;
      assign net_pma_tx_underflow_o = '0;
      assign net_pma_rx_bit_overflow_o = '0;
      assign net_pma_rx_block_overflow_o = '0;
      assign net_pma_rx_block_lock_o = '0;
      assign net_pma_rx_hi_ber_o = '0;
'''
count = s.count(old_tie)
s = s.replace(old_tie, new_tie)

s = s.replace(
    'if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2) && (NetPhyMode != 3)) begin',
    'if ((NetPhyMode != 0) && (NetPhyMode != 1) && (NetPhyMode != 2) && (NetPhyMode != 3) && (NetPhyMode != 4)) begin',
    1,
)
s = s.replace(
    'if ((NetDataWidth == 8) && ((NetPhyMode == 2) || (NetPhyMode == 3))) begin',
    'if ((NetDataWidth == 8) && ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4))) begin',
    1,
)

p.write_text(s)
print(f'NetPhyMode=4 PMA16 integration inserted; tieoff replacements={count}')
