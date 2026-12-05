from pathlib import Path

def write_same_nl(path, s):
    p=Path(path)
    old=p.read_bytes()
    crlf=old.count(b'\r\n')*2 >= old.count(b'\n')  # predominantly CRLF
    p.write_bytes(s.replace('\r\n','\n').replace('\n','\r\n' if crlf else '\n').encode('utf-8'))

# Native register leaf: accept synchronized/sticky PCS/PMA status inputs and
# expose them in the per-port status word.
for fn in ['corev_apu/net/g6lc_net_native_regs.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_native_regs.sv']:
    p=Path(fn); s=p.read_bytes().decode('utf-8').replace('\r\n','\n')
    s=s.replace('''  input  logic [NumPorts-1:0] link_up_i,
''','''  input  logic [NumPorts-1:0] link_up_i,
  input  logic [NumPorts-1:0] pcs_hi_ber_i,
  input  logic [NumPorts-1:0] pma_tx_overflow_i,
  input  logic [NumPorts-1:0] pma_tx_underflow_i,
  input  logic [NumPorts-1:0] pma_rx_bit_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_block_overflow_i,
''',1)
    s=s.replace('''          5'h18: rdata_o = {31'h0, link_up_i[counter_port]};
''','''          5'h18: rdata_o = {26'h0, pma_rx_block_overflow_i[counter_port],
                              pma_rx_bit_overflow_i[counter_port], pma_tx_underflow_i[counter_port],
                              pma_tx_overflow_i[counter_port], pcs_hi_ber_i[counter_port],
                              link_up_i[counter_port]};
''',1)
    write_same_nl(fn,s)

# Directed leaf: drive every status bit and check the architected mapping.
p=Path('verif/tb/net/tb_g6lc_net_native_regs.sv')
s=p.read_bytes().decode('utf-8').replace('\r\n','\n')
s=s.replace('''  logic [1:0] link_up = 2'b01;
''','''  logic [1:0] link_up = 2'b01;
  logic [1:0] pcs_hi_ber = 2'b01;
  logic [1:0] pma_tx_overflow = 2'b10;
  logic [1:0] pma_tx_underflow = 2'b01;
  logic [1:0] pma_rx_bit_overflow = 2'b10;
  logic [1:0] pma_rx_block_overflow = 2'b01;
''',1)
s=s.replace('''    .rdata_o(rdata), .error_o(error), .link_up_i(link_up),
''','''    .rdata_o(rdata), .error_o(error), .link_up_i(link_up),
    .pcs_hi_ber_i(pcs_hi_ber), .pma_tx_overflow_i(pma_tx_overflow),
    .pma_tx_underflow_i(pma_tx_underflow), .pma_rx_bit_overflow_i(pma_rx_bit_overflow),
    .pma_rx_block_overflow_i(pma_rx_block_overflow),
''',1)
s=s.replace('''    check_read(16'hf118, 32'd1, "port0 link");
''','''    check_read(16'hf118, 32'h0000_0017, "port0 physical status");
''',1)
s=s.replace('''    wire_beat(1, 1'b0, 4'd8, 1'b1);
    wire_beat(1, 1'b1, 4'd1, 1'b1);

    check_read(16'hf120''','''    wire_beat(1, 1'b0, 4'd8, 1'b1);
    wire_beat(1, 1'b1, 4'd1, 1'b1);
    check_read(16'hf138, 32'h0000_001a, "port1 physical status");
    check_read(16'hf120''',1)
write_same_nl(p,s)
print('native phy status leaf patched')
