import re, os
p='/opt/testharness/runs/hyp8-bootwitness-1cpu/output/run-hyp8.log'
d=open(p,'rb').read()
c=re.findall(rb'cyc=(\d+)', d)
r=re.findall(rb'retired=(\d+)', d)
print('1cpu: cyc', c[-1].decode() if c else '0', 'ret', r[-1].decode() if r else '0')
# any errors/hangs?
txt=d.decode(errors='replace')
for k in ['error','assert','hang','trap','fault']:
    n=txt.lower().count(k)
    if n: print('  keyword',k,'count',n)
# preload line correct?
m=re.search(r'\[preload\] FDT@0x1e000 magic_be=0x([0-9a-f]+)', txt)
print('fdt magic ok:', m.group(1) if m else 'NO PRELOAD LINE')
