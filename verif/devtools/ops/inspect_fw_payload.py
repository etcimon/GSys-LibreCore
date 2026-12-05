import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="readelf -l /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | sed -n '1,100p'; echo SECTIONS; readelf -S /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | grep -E 'payload|\.text|\.data' | head -30"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
