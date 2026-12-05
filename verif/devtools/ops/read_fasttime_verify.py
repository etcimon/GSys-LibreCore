import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='find /opt/testharness/runs/fw-fasttime-verify -maxdepth 3 -type f -printf "%p %s\n" | sort; echo LOGS; for f in /opt/testharness/runs/fw-fasttime-verify/*.log /opt/testharness/runs/fw-fasttime-verify/output/*.log /opt/testharness/runs/fw-fasttime-verify/results.json; do echo ==== $f; cat $f 2>/dev/null | tail -80; done; echo SHA; sha256sum /opt/testharness/runs/fw-fasttime-verify/output/fw_payload.elf /opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf 2>/dev/null; cmp -s /opt/testharness/runs/fw-fasttime-verify/output/fw_payload.elf /opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf && echo BYTE_IDENTICAL || echo DIFFER'
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
