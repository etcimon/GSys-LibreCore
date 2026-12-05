import sys
d=open('/opt/testharness/runs/hyp8-net-netprobe57-drain/output/run-hyp8.log','rb').read().replace(bytes([0]),b'').decode('latin1')
keep=[l for l in d.splitlines() if any(k in l for k in ['mc_','verdict','CPU time','Wall clock','retirement gap'])]
print('\n'.join(keep[-14:]))
