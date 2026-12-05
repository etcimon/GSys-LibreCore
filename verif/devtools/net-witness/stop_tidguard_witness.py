import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("ps -eo pid,cmd | grep '/opt/testharness/runs/hyp8-integ-poshead-tidguard/output/model/Variane_testharness' | grep fw_payload | grep -v grep | awk '{print $1}' | xargs -r kill; echo stopped",check=False,capture=True,timeout=20)
 print(p.stdout,p.stderr[-200:])
finally:r.close()
