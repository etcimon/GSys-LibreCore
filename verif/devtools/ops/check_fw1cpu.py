import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="sha256sum /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null; ls -l /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=20)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally: r.close()
