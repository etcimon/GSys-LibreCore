import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("ls /opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/inputs 2>/dev/null | sed 's/\.elf$//' | grep -E 'amo|sv39|spin|lock' | head -80",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
