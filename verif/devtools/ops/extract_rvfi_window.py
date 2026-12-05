import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
center=int(sys.argv[1]) if len(sys.argv)>1 else 15280364
span=int(sys.argv[2]) if len(sys.argv)>2 else 120
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=f"sed -n '{max(1,center-span)},{center+span}p' /opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout)
finally:r.close()
