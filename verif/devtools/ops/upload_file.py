"""Upload a local file to the remote testharness via chunked base64 over the proxy.
Usage: python upload_file.py <local> <remote_path>"""
import base64, subprocess, sys, os

def run(cmd):
    env = dict(os.environ, PYTHONUTF8='1')
    r = subprocess.run(['python', 'verif/regress/remote/testharness_proxy.py', 'shell', cmd],
                       capture_output=True, text=True, env=env, cwd=r'E:\cva6')
    return r.stdout

def upload(local, remote):
    data = open(local, 'rb').read()
    b64 = base64.b64encode(data).decode()
    print(run(f"rm -f /tmp/up.b64")[-80:], end='')
    CH = 5000
    for i in range(0, len(b64), CH):
        chunk = b64[i:i+CH]
        run(f"echo {chunk} >> /tmp/up.b64")
    out = run(f"cat /tmp/up.b64 | base64 -d > {remote} && md5sum {remote}")
    print(out.strip().splitlines()[-1] if out.strip() else 'NO-OUTPUT')
    import hashlib
    print('local md5:', hashlib.md5(data).hexdigest())

if __name__ == '__main__':
    upload(sys.argv[1], sys.argv[2])
