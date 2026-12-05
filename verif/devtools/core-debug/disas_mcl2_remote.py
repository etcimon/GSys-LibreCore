import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd = """objdump -d /opt/testharness/runs/mc-directed-l3pf-r704fix/output/elf/mc_l2_write_read.elf 2>/dev/null | sed -n '/80000060:/,/800000a0:/p' | head -80"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
