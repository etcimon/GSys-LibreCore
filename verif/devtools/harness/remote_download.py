import sys,base64,contextlib
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
if len(sys.argv)<3:
    raise SystemExit('usage: remote_download.py remote-path local-path [timeout]')
remote,local=sys.argv[1],sys.argv[2]
for prefix in ("C:/Program Files/Git/", "C:/PROGRA~1/Git/"):
    if remote.startswith(prefix):
        remote = "/" + remote[len(prefix):]
timeout=float(sys.argv[3]) if len(sys.argv)>3 else 30
with contextlib.redirect_stdout(sys.stderr):
    r=th.Remote(th.HOST)
    r.start_master()
    try:
        p=r.run('base64 -w0 '+th.shlex.quote(remote),check=False,capture=True,timeout=timeout)
    finally:
        r.close()
if p.returncode!=0:
    sys.stderr.write(p.stderr or '')
    raise SystemExit(p.returncode)
data=base64.b64decode(p.stdout.strip())
with open(local,'wb') as f: f.write(data)
print(f'{local} {len(data)}')
