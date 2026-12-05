import sys, base64
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

def run_remote_py(code, timeout=60):
    b64 = base64.b64encode(code.encode()).decode()
    r = th.Remote(th.HOST); r.start_master()
    try:
        cmd = "printf %s " + b64 + " | base64 -d > /tmp/qsql.py && python3 /tmp/qsql.py"
        p = r.run(cmd, check=False, capture=True, timeout=timeout)
        print(p.stdout)
        if p.stderr:
            print('STDERR', p.stderr)
    finally:
        r.close()
