from pathlib import Path
import shutil

pairs = [
 ('corev_apu/net/g6lc_net_virtio_mmio.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv'),
 ('corev_apu/net/g6lc_net_virtio_port.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port.sv'),
 ('corev_apu/net/g6lc_net_virtio_port64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port64.sv'),
 ('corev_apu/net/g6lc_net_virtio_switch.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch.sv'),
 ('corev_apu/net/g6lc_net_virtio_switch64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch64.sv'),
]

def rep(p, old, new, count=1):
    s=p.read_text()
    n=s.count(old)
    if n != count:
        raise SystemExit(f'{p}: expected {count} got {n}: {old[:80]!r}')
    p.write_text(s.replace(old,new,count))

# MMIO: expose live link state in the virtio-net status byte.
p=Path('corev_apu/net/g6lc_net_virtio_mmio.sv')
rep(p,'    input  logic        testmode_i,\n','    input  logic        testmode_i,\n    input  logic        link_up_i,\n')
rep(p,"2: rdata_o = {8'h00, 8'h01, MacAddress[47:40], MacAddress[39:32]};",
    "2: rdata_o = {8'h00, 7'h0, link_up_i, MacAddress[47:40], MacAddress[39:32]};")

# One-port wrappers.
for name in ['g6lc_net_virtio_port.sv','g6lc_net_virtio_port64.sv']:
    p=Path('corev_apu/net')/name
    rep(p,'    input  logic        testmode_i,\n','    input  logic        testmode_i,\n    input  logic        link_up_i,\n')
    rep(p,'.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),\n',
        '.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i),\n')

# Multiport switches.
for name in ['g6lc_net_virtio_switch.sv','g6lc_net_virtio_switch64.sv']:
    p=Path('corev_apu/net')/name
    rep(p,'    input  logic        testmode_i,\n','    input  logic        testmode_i,\n    input  logic [NumPorts-1:0] link_up_i,\n')
    rep(p,'.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),\n',
        '.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i[p]),\n')

# Keep mirrored leaf copies byte-identical.
for src,dst in pairs:
    shutil.copyfile(src,dst)

# SoC endpoint wrappers.
for name in ['g6lc_net_soc_ep.sv','g6lc_net_soc_ep64.sv']:
    p=Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net')/name
    rep(p,'  input  logic testmode_i,\n','  input  logic testmode_i,\n  input  logic [NumPorts-1:0] link_up_i,\n')
    rep(p,'.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i),\n',
        '.clk_i(clk_i), .rst_ni(rst_ni), .testmode_i(testmode_i), .link_up_i(link_up_i),\n')

# Directed benches tie link up except the MMIO test, which toggles it.
for tb,port in [
 ('tb_g6lc_net_virtio_mmio.sv','mmio'),
 ('tb_g6lc_net_virtio_port.sv','port'),
 ('tb_g6lc_net_virtio_port64.sv','port'),
 ('tb_g6lc_net_virtio_switch.sv','switch'),
 ('tb_g6lc_net_virtio_switch64.sv','switch'),
]:
    p=Path('verif/tb/net')/tb
    s=p.read_text()
    if port=='mmio':
        old='.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0),'
        if old not in s: raise SystemExit(f'{tb}: mmio inst pattern missing')
        s=s.replace(old,'.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0), .link_up_i(link_up),',1)
        if 'logic link_up' not in s:
            # place beside clock/reset declarations
            if 'logic rst_n;' in s:
                s=s.replace('logic rst_n;','logic rst_n;\n  logic link_up;',1)
            elif 'logic rst_n =' in s:
                s=s.replace('logic rst_n =','logic link_up = 1\'b1;\n  logic rst_n =',1)
            else:
                raise SystemExit(f'{tb}: rst decl pattern missing')
        # initialize high before reset if an initial block exists; detailed toggle added separately
    elif port=='port':
        old='.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0),'
        if old not in s: raise SystemExit(f'{tb}: port inst pattern missing')
        s=s.replace(old,'.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0), .link_up_i(1\'b1),',1)
    else:
        old='.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0),'
        if old not in s: raise SystemExit(f'{tb}: switch inst pattern missing')
        s=s.replace(old,'.clk_i(clk), .rst_ni(rst_n), .testmode_i(1\'b0), .link_up_i({NumPorts{1\'b1}}),',1)
    p.write_text(s)

print('link status threaded through network hierarchy')
