import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd = """cat /opt/testharness/runs/hyp8-witness-l3pf-r704fix/launch.sh;echo ---;ls -l /proc/1421618/fd/1 /proc/1421618/fd/2 2>/dev/null;echo ---stat;cat /proc/1421618/stat 2>/dev/null | cut -d' ' -f1-25"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
