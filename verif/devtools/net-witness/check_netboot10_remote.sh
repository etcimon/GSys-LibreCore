echo POST10
cat /opt/testharness/runs/netboot10-postfinal.log 2>/dev/null
echo LOOP10
grep -aE "SUCCESS|FAILED|TERMINATED|l1_acc" /opt/testharness/runs/hyp8-net-netboot10-loopback-final/output/run.log 2>/dev/null | tail -8
echo UART10
python3 - <<'PYREMOTE'
import re, os
p='/opt/testharness/runs/hyp8-net-netboot10-linuxboot/output/run-hyp8.log'
if os.path.exists(p):
 d=open(p,'rb').read()
 s=b''.join(m.group(1) for m in re.finditer(rb'\[uart\] (.)',d,re.S)).decode(errors='replace')
 print('chars',len(s),'virtio',s.lower().find('virtio'),'randommac',s.lower().find('random mac'),'eth0',s.lower().find('eth0'),'login',s.lower().find('login:'))
 print(s[-1000:])
else: print('missing')
PYREMOTE
