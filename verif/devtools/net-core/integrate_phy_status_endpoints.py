from pathlib import Path

def load(p): return Path(p).read_bytes().decode('utf-8').replace('\r\n','\n')
def save(p,s):
    old=Path(p).read_bytes()
    crlf=old.count(b'\r\n')*2 >= old.count(b'\n')
    Path(p).write_bytes(s.replace('\r\n','\n').replace('\n','\r\n' if crlf else '\n').encode('utf-8'))

ports='''  input  logic [NumPorts-1:0] link_up_i,
  input  logic [NumPorts-1:0] pcs_hi_ber_i,
  input  logic [NumPorts-1:0] pma_tx_overflow_i,
  input  logic [NumPorts-1:0] pma_tx_underflow_i,
  input  logic [NumPorts-1:0] pma_rx_bit_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_block_overflow_i,
'''
conns='''    .rdata_o(native_rdata), .error_o(native_error), .link_up_i(link_up_i),
    .pcs_hi_ber_i(pcs_hi_ber_i), .pma_tx_overflow_i(pma_tx_overflow_i),
    .pma_tx_underflow_i(pma_tx_underflow_i), .pma_rx_bit_overflow_i(pma_rx_bit_overflow_i),
    .pma_rx_block_overflow_i(pma_rx_block_overflow_i),
'''
for fn in ['build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep64.sv',
           'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv']:
    s=load(fn)
    s=s.replace('  input  logic [NumPorts-1:0] link_up_i,\n',ports,1)
    s=s.replace('    .rdata_o(native_rdata), .error_o(native_error), .link_up_i(link_up_i),\n',conns,1)
    save(fn,s)

# Simulation endpoints have no PCS/PMA adaptation; tie physical diagnostics off.
fn='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv'
s=load(fn)
s=s.replace(".clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(1'b0), .link_up_i('1),\n",
            ".clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(1'b0), .link_up_i('1),\n          .pcs_hi_ber_i('0), .pma_tx_overflow_i('0), .pma_tx_underflow_i('0),\n          .pma_rx_bit_overflow_i('0), .pma_rx_block_overflow_i('0),\n")
save(fn,s)
print('endpoints and harness patched')
