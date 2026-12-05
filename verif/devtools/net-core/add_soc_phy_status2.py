from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
s=p.read_bytes().decode().replace('\r\n','\n')
def rep(old,new,name):
 global s
 if old not in s: raise SystemExit('missing '+name)
 s=s.replace(old,new,1)

rep('''          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          g6lc_net_xgmii_tx #(''','''          rstgen i_net_xgmii_rx_rstgen (
            .clk_i(net_xgmii_rx_clk_i[xgmii_port]), .rst_ni(rst_ni & (~ndmreset)),
            .test_mode_i(test_mode_i), .rst_no(net_xgmii_rx_rst_n[xgmii_port]), .init_no()
          );

          logic pma_tx_overflow_sticky, pma_tx_underflow_sticky;
          logic pma_rx_bit_overflow_sticky, pma_rx_block_overflow_sticky;
          logic [1:0] pcs_hi_ber_sync_q, pma_tx_overflow_sync_q, pma_tx_underflow_sync_q;
          logic [1:0] pma_rx_bit_overflow_sync_q, pma_rx_block_overflow_sync_q;

          g6lc_net_xgmii_tx #(''','xgmii status declarations')

rep('''            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1'b0;
            assign net_link_up[xgmii_port] = 1'b1;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins''','''            assign net_pcs_rx_hi_ber_o[xgmii_port] = 1'b0;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
            assign net_link_up[xgmii_port] = 1'b1;
          end else if (NetPhyMode == 3) begin : gen_pcs_pins''','mode2 status zero')

rep('''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end else begin : gen_pma16_pins''','''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
            assign pma_tx_overflow_sticky = 1'b0;
            assign pma_tx_underflow_sticky = 1'b0;
            assign pma_rx_bit_overflow_sticky = 1'b0;
            assign pma_rx_block_overflow_sticky = 1'b0;
          end else begin : gen_pma16_pins''','mode3 status zero')

rep('''            assign xgmii_rxd_int[xgmii_port*64 +: 64] = pcs_rx_xgmii_data;
            assign xgmii_rxc_int[xgmii_port*8 +: 8] = pcs_rx_xgmii_ctrl;
          end

          if (NetPhyMode != 2) begin : gen_pcs_link_sync''','''            always_ff @(posedge net_xgmii_tx_clk_i[xgmii_port] or negedge net_xgmii_tx_rst_n[xgmii_port]) begin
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

          // hi-BER is a level with hysteresis. Gearbox overflow/underflow
          // events are sticky-until-reset so a short source-domain pulse cannot
          // be missed by the two-flop uncore synchronizers below.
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
              pma_rx_block_overflow_sync_q <= {pma_rx_block_overflow_sync_q[0], pma_rx_block_overflow_sticky};
            end
          end
          assign net_pcs_hi_ber_unc[xgmii_port] = pcs_hi_ber_sync_q[1];
          assign net_pma_tx_overflow_unc[xgmii_port] = pma_tx_overflow_sync_q[1];
          assign net_pma_tx_underflow_unc[xgmii_port] = pma_tx_underflow_sync_q[1];
          assign net_pma_rx_bit_overflow_unc[xgmii_port] = pma_rx_bit_overflow_sync_q[1];
          assign net_pma_rx_block_overflow_unc[xgmii_port] = pma_rx_block_overflow_sync_q[1];

          if (NetPhyMode != 2) begin : gen_pcs_link_sync''','pma status capture')
p.write_bytes(s.replace('\n','\r\n').encode())
print('soc xgmii/pma status capture patched')
