import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
args=[a for a in sys.argv[1:] if a != '--force']
TAG=args[0] if args else 'mc-directed-wfifo-t1'
r=th.Remote(th.HOST); r.start_master()
cmd=f"python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force {TAG} 2>&1 | tail -30"
p=r.run(cmd,check=False,capture=True,timeout=120)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-1000:])
r.close()
