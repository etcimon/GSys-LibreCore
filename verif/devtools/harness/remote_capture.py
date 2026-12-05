import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd=sys.stdin.read() if len(sys.argv)<2 else sys.argv[1]
r=th.Remote(th.HOST)
r.start_master()
try:
    p=r.run(cmd,check=False,capture=True,timeout=float(sys.argv[2]) if len(sys.argv)>2 else 20)
    sys.stdout.write(p.stdout or '')
    if p.stderr: sys.stderr.write(p.stderr)
    sys.exit(0 if p.returncode==0 else p.returncode)
finally:
    r.close()
