from pathlib import Path
fn='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv'
p=Path(fn)
s=p.read_bytes().decode('utf-8').replace('\r\n','\n')

def rep(old,new,desc):
    global s
    if old not in s: raise SystemExit('missing '+desc)
    s=s.replace(old,new,1)

rep('''  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;
  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;
''','''  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;
  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;
  logic [G6LCCfg.NetNumPorts-1:0] net_pcs_hi_ber_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_underflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_bit_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_block_overflow_unc;
''','status declarations')

rep('''        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),''','''        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .pcs_hi_ber_i(net_pcs_hi_ber_unc), .pma_tx_overflow_i(net_pma_tx_overflow_unc),
        .pma_tx_underflow_i(net_pma_tx_underflow_unc), .pma_rx_bit_overflow_i(net_pma_rx_bit_overflow_unc),
        .pma_rx_block_overflow_i(net_pma_rx_block_overflow_unc),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),''','endpoint status connections')

zeros='''      assign net_pcs_hi_ber_unc = '0;
      assign net_pma_tx_overflow_unc = '0;
      assign net_pma_tx_underflow_unc = '0;
      assign net_pma_rx_bit_overflow_unc = '0;
      assign net_pma_rx_block_overflow_unc = '0;
'''
# GMII branch.
rep('''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
    end else if ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4)) begin : gen_net_xgmii_phy''','''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
'''+zeros+'''    end else if ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4)) begin : gen_net_xgmii_phy''','gmii zero status')
# Invalid-width branch.
rep('''        assign net_pcs_rx_block_lock_o = '0;
        assign net_pcs_rx_hi_ber_o = '0;
      end
      assign net_phy_rx_ready_o = '0;''','''        assign net_pcs_rx_block_lock_o = '0;
        assign net_pcs_rx_hi_ber_o = '0;
'''+zeros.replace('      assign','        assign')+'''      end
      assign net_phy_rx_ready_o = '0;''','invalid width zero status')
# Stream branch.
rep('''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
    end

    // The endpoint and DMA engine run in the uncore fabric domain''','''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
'''+zeros+'''    end

    // The endpoint and DMA engine run in the uncore fabric domain''','stream zero status')

p.write_bytes(s.replace('\n','\r\n').encode('utf-8'))
print('soc status declarations, endpoints and zero branches patched')
