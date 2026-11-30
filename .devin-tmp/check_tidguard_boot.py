import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd = "echo SNAP; cat /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/tidguard-verdict.txt 2>/dev/null | head -35; echo CYC; grep cycprog /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/run-hyp8.log 2>/dev/null | tail -4; echo SIG; grep -E 'OpenSBI|bootconsole|bad/missing|invalid opcode|page fault|access fault|Linux' /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/run-hyp8.log 2>/dev/null | tail -15; echo PS; ps -eo pid,etime,cmd | grep fw_payload.elf | grep -v grep | tail -3"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-6000:])
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
