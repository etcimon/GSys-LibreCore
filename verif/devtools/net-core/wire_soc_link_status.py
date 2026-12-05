from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
s=p.read_text()
def rep(old,new,count=1):
 global s
 n=s.count(old)
 if n!=count: raise SystemExit(f'count {n} expected {count}: {old[:90]!r}')
 s=s.replace(old,new,count)

rep('  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;\n',
    '  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;\n  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;\n')
# Both endpoint instantiations.
rep('.clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i),\n',
    '.clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),\n',2)
# Legacy/non-serdes modes preserve the previous always-up software-visible behavior.
rep('      assign net_ep_rx_len = \'0;\n      assign net_ep_rx_sof = \'0;\n      assign net_phy_rx_ready_o = \'0;\n',
    '      assign net_ep_rx_len = \'0;\n      assign net_ep_rx_sof = \'0;\n      assign net_link_up = \'1;\n      assign net_phy_rx_ready_o = \'0;\n',1)
# XGMII raw mode has no PCS lock source in the digital controller.
rep('            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1\'b0;\n          end else if (NetPhyMode == 3) begin : gen_pcs_pins\n',
    '            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1\'b0;\n            assign net_link_up[xgmii_port] = 1\'b1;\n          end else if (NetPhyMode == 3) begin : gen_pcs_pins\n',1)
# Mode 3 now exposes real RX PCS status, then synchronize it into the uncore domain.
rep('            assign net_pcs_rx_block_lock_o[xgmii_port] = 1\'b0;\n            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1\'b0;\n\n            g6lc_net_pcs64_tx_channel',
    '\n            g6lc_net_pcs64_tx_channel',1)
rep('              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),\n              .block_lock_o(), .slip_o(), .hi_ber_o(), .invalid_window_count_o()\n',
    '              .bad_block_o(net_pcs_rx_bad_block_o[xgmii_port]),\n              .block_lock_o(net_pcs_rx_block_lock_o[xgmii_port]), .slip_o(),\n              .hi_ber_o(net_pcs_rx_hi_ber_o[xgmii_port]), .invalid_window_count_o()\n',1)
# Insert per-port synchronizers after the mode-specific conditional, before xgmii internal RX assignments.
old='''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end
        end
'''
new='''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end

          if (NetPhyMode != 2) begin : gen_pcs_link_sync
            logic [1:0] link_sync_q;
            always_ff @(posedge clk_uncore_i or negedge ndmreset_n) begin
              if (!ndmreset_n) begin
                link_sync_q <= '0;
              end else begin
                link_sync_q <= {link_sync_q[0], net_pcs_rx_block_lock_o[xgmii_port]};
              end
            end
            assign net_link_up[xgmii_port] = link_sync_q[1];
          end
        end
'''
rep(old,new,1)
# Invalid width, stream, and disabled network assignments.
rep('        assign net_ep_tx_ready = \'0;\n        assign net_ep_rx_valid = \'0;\n',
    '        assign net_ep_tx_ready = \'0;\n        assign net_link_up = \'0;\n        assign net_ep_rx_valid = \'0;\n',1)
rep('      assign net_ep_tx_ready = net_phy_tx_ready_i;\n',
    '      assign net_ep_tx_ready = net_phy_tx_ready_i;\n      assign net_link_up = \'1;\n',1)
rep('    assign net_irqs = \'0;\n',
    '    assign net_irqs = \'0;\n    assign net_link_up = \'0;\n',1)
p.write_text(s)
print('soc link status wired')
