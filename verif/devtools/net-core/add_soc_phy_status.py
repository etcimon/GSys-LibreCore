from pathlib import Path
fn='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv'
p=Path(fn)
s=p.read_bytes().decode('utf-8').replace('\r\n','\n')

# Uncore-domain synchronized diagnostic status vectors.
s=s.replace('''  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;
  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;
''','''  logic [G6LCCfg.NetNumPorts-1:0] net_irqs;
  logic [G6LCCfg.NetNumPorts-1:0] net_link_up;
  logic [G6LCCfg.NetNumPorts-1:0] net_pcs_hi_ber_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_tx_underflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_bit_overflow_unc;
  logic [G6LCCfg.NetNumPorts-1:0] net_pma_rx_block_overflow_unc;
''',1)

# Connect the endpoint native status inputs in both datapath widths.
s=s.replace('''        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),''','''        .clk_i(clk_uncore_i), .rst_ni(ndmreset_n), .testmode_i(test_mode_i), .link_up_i(net_link_up),
        .pcs_hi_ber_i(net_pcs_hi_ber_unc), .pma_tx_overflow_i(net_pma_tx_overflow_unc),
        .pma_tx_underflow_i(net_pma_tx_underflow_unc), .pma_rx_bit_overflow_i(net_pma_rx_bit_overflow_unc),
        .pma_rx_block_overflow_i(net_pma_rx_block_overflow_unc),
        .net_slv_req_i(mst_req[g6lc_soc::Ethernet]),''')

# Non-PCS/PMA branches expose zeroed status.
for needle in [
'''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
    end else if ((NetPhyMode == 2) || (NetPhyMode == 3) || (NetPhyMode == 4)) begin : gen_net_xgmii_phy''',
'''        assign net_pcs_rx_block_lock_o = '0;
        assign net_pcs_rx_hi_ber_o = '0;
      end
      assign net_phy_rx_ready_o = '0;''',
'''      assign net_pcs_rx_block_lock_o = '0;
      assign net_pcs_rx_hi_ber_o = '0;
    end

    // The endpoint and DMA engine run in the uncore fabric domain''']:
    if needle not in s: raise SystemExit('zero-status needle missing:\n'+needle[:120])
    repl=needle.replace('''      assign net_pcs_rx_hi_ber_o = '0;''','''      assign net_pcs_rx_hi_ber_o = '0;
      assign net_pcs_hi_ber_unc = '0;
      assign net_pma_tx_overflow_unc = '0;
      assign net_pma_tx_underflow_unc = '0;
      assign net_pma_rx_bit_overflow_unc = '0;
      assign net_pma_rx_block_overflow_unc = '0;''')
    # The second needle is indented two extra spaces; normalize the inserted text there.
    if needle.startswith('        '):
        repl=repl.replace('\n      assign net_pcs_hi_ber_unc','\n        assign net_pcs_hi_ber_unc')
        repl=repl.replace('\n      assign net_pma_','\n        assign net_pma_')
    s=s.replace(needle,repl,1)

# Declare per-port sticky status and synchronizer state in the XGMII port scope.
needle='''          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          g6lc_net_xgmii_tx #('''
repl='''          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          logic pma_tx_overflow_sticky, pma_tx_underflow_sticky;
          logic pma_rx_bit_overflow_sticky, pma_rx_block_overflow_sticky;
          logic [1:0] pcs_hi_ber_sync_q, pma_tx_overflow_sync_q, pma_tx_underflow_sync_q;
          logic [1:0] pma_rx_bit_overflow_sync_q, pma_rx_block_overflow_sync_q;

          g6lc_net_xgmii_tx #('''
if needle not in s: raise SystemExit('xgmii declaration needle missing')
s=s.replace(needle,repl,1)

# In raw XGMII mode there is no PMA16 status.
needle='''            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1'b0;
            assign net_link_up[xgmii_port] = 1'b1;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins'''
repl='''            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1'b0;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
            assign net_link_up[xgmii_port] = 1'b1;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins'''
if needle not in s: raise SystemExit('mode2 sticky zero needle missing')
s=s.replace(needle,repl,1)

# In PCS mode hi-BER exists but there is no gearbox/PMA16 status.
needle='''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end else begin : gen_pma16_pins'''
repl='''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
          end else begin : gen_pma16_pins'''
if needle not in s: raise SystemExit('mode3 sticky zero needle missing')
s=s.replace(needle,repl,1)

# Capture short-lived gearbox/PCS event pulses as sticky level diagnostics in
# their native clock domains inside PMA16 mode.
needle='''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end

          if (NetPhyMode != 2) begin : gen_pcs_link_sync'''
repl='''            always_ff @(posedge net_xgmii_tx_clk_i[xgmii_port] or negedge net_xgmii_tx_rst_n[xgmii_port]) begin
              if (!net_xgmii_tx_rst_n[xgmii_port]) pma_tx_overflow_sticky <= 1'b0;
              else if (net_pma_tx_overflow_o[xgmii_port]) pma_tx_overflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_pma_tx_clk_i[xgmii_port] or negedge pma_tx_rst_n) begin
              if (!pma_tx_rst_n) pma_tx_underflow_sticky <= 1'b0;
              else if (net_pma_tx_underflow_o[xgmii_port]) pma_tx_underflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_pma_rx_clk_i[xgmii_port] or negedge pma_rx_rst_n) begin
              if (!pma_rx_rst_n) pma_rx_bit_overflow_sticky <= 1'b0;
              else if (net_pma_rx_bit_overflow_o[xgmii_port]) pma_rx_bit_overflow_sticky <= 1'b1;
            end
            always_ff @(posedge net_xgmii_rx_clk_i[xgmii_port] or negedge net_xgmii_rx_rst_n[xgmii_port]) begin
              if (!net_xgmii_rx_rst_n[xgmii_port]) pma_rx_block_overflow_sticky <= 1'b0;
              else if (net_pma_rx_block_overflow_o[xgmii_port]) pma_rx_block_overflow_sticky <= 1'b1;
            end

            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end

          // Synchronize level/sticky physical diagnostics into the endpoint's
          // uncore register domain. hi-BER is a level with hysteresis; gearbox
          // overflow/underflow events are sticky-until-reset above so a short
          // source-domain pulse cannot be missed by this two-flop synchronizer.
          always_ff @(posedge clk_uncore_i or negedge ndmreset_n) begin
            if (!ndmreset_n) begin
              pcs_hi_ber_sync_q <= '0;
              pma_tx_overflow_sync_q <= '0;
              pma_tx_underflow_sync_q <= '0;
              pma_rx_bit_overflow_sync_q <= '0;
              pma_rx_block_overflow_sync_q <= '0;
            end else begin
              pcs_hi_ber_sync_q <= {pcs_hi_ber_sync_q[0], net_pcs_rx_hi_ber_o[xgmii_port]};
              pma_tx_overflow_sync_q <= {pma_tx_overflow_sync_q[0], pma_tx_overflow_sticky};
              pma_tx_underflow_sync_q <= {pma_tx_underflow_sync_q[0], pma_tx_underflow_sticky};
              pma_rx_bit_overflow_sync_q <= {pma_rx_bit_overflow_sync_q[0], pma_rx_bit_overflow_sticky};
              pma_rx_block_overflow_sync_q <= {pma_rx_block_overflow_sync_q[0], pma_rx_b
