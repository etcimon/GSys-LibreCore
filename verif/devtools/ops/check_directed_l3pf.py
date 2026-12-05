import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo '---files'; find /opt/testharness/runs/mc-directed-l3pf-r704fix/output -maxdepth 2 -type f -printf '%p %s\n' 2>/dev/null | head -60; echo '---runlogs'; for f in /opt/testharness/runs/mc-directed-l3pf-r704fix/output/*.log; do echo XX$f; tail -15 "$f"; done 2>/dev/null; echo '---runner'; tail -80 /opt/testharness/runs/mc-directed-l3pf-r704fix/output/run_hyp8_mc_directed.log 2>/dev/null; echo '---procs'; ps -eo pid,etime,pcpu,args | grep -E 'mc-directed-l3pf|Variane_testharness' | grep -v grep | head -10"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-800:])
r.close()
