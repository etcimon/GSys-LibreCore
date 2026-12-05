import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="python3 - <<'PY2'\nimport re\ntry:t=open('/opt/testharness/runs/mc-directed-l3pf4xpgqr-t1/output/mc_l3_stride_scan.log',errors='replace').read().splitlines()\nexcept FileNotFoundError:t=[]\nfor x in t:\n if '[cycprog]' in x and 'gen_core[0]' in x and ' hart=0 ' in x: print(x[-160:])\nPY2"
p=r.run(cmd+" | tail -8",check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
