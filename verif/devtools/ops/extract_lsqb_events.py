import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 path='/opt/testharness/runs/hyp8-bootwitness-sfencefix-freezetrace/output/run-hyp8.log'
 cmd=f"grep '\[lsqb-evt\]' {path} 2>/dev/null | head -300; echo ---TAIL_EVENTS---; grep '\[lsqb-evt\]' {path} 2>/dev/null | tail -200; echo ---FULL_TRANSITIONS---; awk '/\[lsqb\]/ && ($0 !~ /cnt=0 rd=00 wp=00/)' {path} 2>/dev/null | head -80; echo ---FULL_TAIL---; awk '/\[lsqb\]/ && ($0 !~ /cnt=0 rd=00 wp=00/)' {path} 2>/dev/null | tail -80"
 p=r.run(cmd,check=False,capture=True,timeout=120)
 print(p.stdout[-30000:])
 if p.stderr: print('ERR',p.stderr[-1000:])
finally:r.close()
