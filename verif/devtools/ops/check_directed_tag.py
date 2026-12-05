import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'mc-directed-wfifo-t1'
r=th.Remote(th.HOST); r.start_master()
cmd=f"""echo '---files'; find /opt/testharness/runs/{TAG}/output -maxdepth 2 -type f -printf '%p %s\\n' 2>/dev/null | head -30; echo '---runlogs'; for f in /opt/testharness/runs/{TAG}/output/*.log; do echo XX$f; tail -8 "$f"; done 2>/dev/null; echo '---procs'; ps -eo pid,etime,pcpu,args | grep -E '{TAG}|Variane_testharness' | grep -v grep | head -8"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
