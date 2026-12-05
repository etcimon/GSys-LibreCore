from pathlib import Path

base = Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net')

# Wide endpoint.
p = base / 'g6lc_net_soc_ep64.sv'
s = p.read_text(encoding='utf-8')
s = s.replace('''  parameter bit          CacheInvalEn = 1'b1,
  parameter int unsigned InvalLineBytes = 16,''', '''  parameter bit          CacheInvalEn = 1'b1,
  parameter int unsigned PhyMode = 0,
  parameter int unsigned InvalLineBytes = 16,''')
s = s.replace('''  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;''', '''  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;
  logic native_sel;
  logic [31:0] switch_rdata, native_rdata;
  logic switch_error, native_error;''')
s = s.replace('''    .req_i(net_reg_req), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(net_reg_rdata),
    .rvalid_o(), .error_o(net_reg_error), .irq_o(net_irq),''', '''    .req_i(net_reg_req && !native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(switch_rdata),
    .rvalid_o(), .error_o(switch_error), .irq_o(net_irq),''')
needle = '''  );

  assign eth_tx_valid_o = net_txv;'''
insert = '''  );

  assign native_sel = net_reg_addr[15:12] == 4'hf;
  assign net_reg_rdata = native_sel ? native_rdata : switch_rdata;
  assign net_reg_error = native_sel ? native_error : switch_error;

  // Native G6LC personality: capability/status diagnostics plus non-invasive
  // wire counters. It is deliberately independent of the stock virtio path.
  g6lc_net_native_regs #(
    .NumPorts(NumPorts), .DataWidth(64), .PhyMode(PhyMode), .QueueDepth(QueueDepth),
    .SpeedMbps(SpeedMbps), .Mtu(Mtu), .CacheInvalEn(CacheInvalEn),
    .MacBase(MacBase), .DeviceFeatures(DeviceFeatures)
  ) i_native_regs (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
    .req_i(net_reg_req && native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb),
    .rdata_o(native_rdata), .error_o(native_error), .link_up_i(link_up_i),
    .tx_beat_valid_i(net_txv & net_txr), .tx_beat_bytes_i(net_txlen),
    .tx_frame_valid_i((net_txv & net_txr) & net_txe),
    .rx_beat_valid_i(net_rxv & net_rxr), .rx_beat_bytes_i(net_rxlen),
    .rx_frame_valid_i((net_rxv & net_rxr) & net_rxe)
  );

  assign eth_tx_valid_o = net_txv;'''
if needle not in s: raise SystemExit('wide insertion needle missing')
s = s.replace(needle, insert, 1)
p.write_text(s, encoding='utf-8')

# Byte endpoint.
p = base / 'g6lc_net_soc_ep.sv'
s = p.read_text(encoding='utf-8')
s = s.replace('''  parameter bit          CacheInvalEn = 1'b1,
  parameter [47:0]       MacBase''', '''  parameter bit          CacheInvalEn = 1'b1,
  parameter int unsigned PhyMode = 0,
  parameter [47:0]       MacBase''')
s = s.replace('''  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;''', '''  logic net_reg_req, net_reg_we, net_reg_error;
  logic [15:0] net_reg_addr;
  logic [31:0] net_reg_wdata, net_reg_rdata;
  logic [3:0] net_reg_wstrb;
  logic native_sel;
  logic [31:0] switch_rdata, native_rdata;
  logic switch_error, native_error;
  logic [NumPorts*4-1:0] net_byte_len;''')
s = s.replace('''  g6lc_axi::resp_t net_up_resp;
  assign net_up_req = '0;''', '''  g6lc_axi::resp_t net_up_resp;
  assign net_up_req = '0;
  assign net_byte_len = {NumPorts{4'd1}};''')
s = s.replace('''    .req_i(net_reg_req), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(net_reg_rdata),
    .rvalid_o(), .error_o(net_reg_error), .irq_o(net_irq),''', '''    .req_i(net_reg_req && !native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb), .rdata_o(switch_rdata),
    .rvalid_o(), .error_o(switch_error), .irq_o(net_irq),''')
needle = '''  );

  assign eth_tx_valid_o = net_txv;'''
insert = '''  );

  assign native_sel = net_reg_addr[15:12] == 4'hf;
  assign net_reg_rdata = native_sel ? native_rdata : switch_rdata;
  assign net_reg_error = native_sel ? native_error : switch_error;

  // Native G6LC personality: capability/status diagnostics plus non-invasive
  // wire counters. It is deliberately independent of the stock virtio path.
  g6lc_net_native_regs #(
    .NumPorts(NumPorts), .DataWidth(8), .PhyMode(PhyMode), .QueueDepth(QueueDepth),
    .SpeedMbps(SpeedMbps), .Mtu(Mtu), .CacheInvalEn(CacheInvalEn),
    .MacBase(MacBase), .DeviceFeatures(DeviceFeatures)
  ) i_native_regs (
    .clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),
    .req_i(net_reg_req && native_sel), .we_i(net_reg_we), .addr_i(net_reg_addr),
    .wdata_i(net_reg_wdata), .wstrb_i(net_reg_wstrb),
    .rdata_o(native_rdata), .error_o(native_error), .link_up_i(link_up_i),
    .tx_beat_valid_i(net_txv & net_txr), .tx_beat_bytes_i(net_byte_len),
    .tx_frame_valid_i((net_txv & net_txr) & net_txe),
    .rx_beat_valid_i(net_rxv & net_rxr), .rx_beat_bytes_i(net_byte_len),
    .rx_frame_valid_i((net_rxv & net_rxr) & net_rxl)
  );

  assign eth_tx_valid_o = net_txv;'''
if needle not in s: raise SystemExit('byte insertion needle missing')
s = s.replace(needle, insert, 1)
p.write_text(s, encoding='utf-8')

# Thread production PHY mode into endpoint capability reporting.
p = Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv')
s = p.read_text(encoding='utf-8')
s = s.replace('.DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .MacBase(NetMacBase), .InvalLineBytes(G6LCCfg.DCACHE_LINE_WIDTH/8)',
              '.DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .PhyMode(NetPhyMode), .MacBase(NetMacBase), .InvalLineBytes(G6LCCfg.DCACHE_LINE_WIDTH/8)')
s = s.replace('.DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .MacBase(NetMacBase)',
              '.DeviceFeatures(NetDeviceFeatures), .CacheInvalEn(NetCacheInvalEn), .PhyMode(NetPhyMode), .MacBase(NetMacBase)', 1)
p.write_text(s, encoding='utf-8')

# Add the native register leaf to the remote simulation file list.
p = Path('verif/regress/remote/hyp8/Flist.hyp8_sim')
s = p.read_text(encoding='utf-8')
needle = '${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_axi_slave32.sv\n'
repl = needle + '${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_native_regs.sv\n'
if 'g6lc_net_native_regs.sv' not in s:
    if needle not in s: raise SystemExit('flist needle missing')
    s = s.replace(needle, repl, 1)
p.write_text(s, encoding='utf-8')
print('integrated native register window')
