dtc -I dtb -O dts /opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7.dtb 2>/dev/null | grep -E 'linux,initrd|bootargs' | head -5
python3 - <<'PY'
import re,subprocess
s=subprocess.run(['dtc','-I','dtb','-O','dts','/opt/testharness/smt2pkg/lean/g6lc-hyp8-initblj12xrdl7.dtb'],capture_output=True,text=True).stdout
m=re.search(r'bootargs = "([^"]*)"',s)
if m:
 x=m.group(1);print('dtlen',len(x),'effective_estimate',len(x+' console=ttyS0,115200n8                                     uio_pdrv_genirq.of_id=g6lc,ai-matrix'))
 print('entries',x.count(',')+1,'has_core_inet',all(z not in x for z in ['inet_init','netlink_proto_init','tcp_congestion_default','inet_blackhole_dev_init']))
PY
