import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 out='/opt/testharness/runs/hyp8-net-netprobe8-f14trace/output'
 pidcmd='if test -f '+out+'/netprobe.pid; then kill $(cat '+out+'/netprobe.pid) 2>/dev/null || true; fi'
 r.run(pidcmd,capture=True,check=False,timeout=10)
 src='/opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/source/verif/net/launch_netprobe.sh'
 r.push(Path('/mnt/e/cva6/verif/net/launch_netprobe.sh'),src)
 cmd='''export TAG=hyp8-net-netprobe8-f14trace; export MODEL=/opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/model/Variane_testharness; export FW=/opt/testharness/runs/hyp8-net-netprobe6-fastfw/fw_payload.elf; export MAX_CYCLES=45000000; export EXTRA_ARGS='+rvfi_f14_trace +trace_from=38670000 +trace_to=38699000'; bash /opt/testharness/runs/hyp8-net-netboot41-f14trace-pgo-build/output/source/verif/net/launch_netprobe.sh; sleep 1; ps -o pid,cmd -p $(cat /opt/testharness/runs/hyp8-net-netprobe8-f14trace/output/netprobe.pid) | tail -1'''
 p=r.run(cmd,capture=True,check=False,timeout=10)
 print(p.stdout[-1500:],p.stderr[-300:])
finally:r.close()
