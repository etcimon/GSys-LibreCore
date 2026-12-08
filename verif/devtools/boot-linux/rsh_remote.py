import subprocess, sys, base64, time
# usage: python rsh.py <scriptfile> [sleep]
def run(script, timeout=100):
    b64 = base64.b64encode(script.encode()).decode()
    cmd = 'echo ' + b64 + ' | base64 -d | bash'
    for i in range(5):
        try:
            r = subprocess.run(['python','verif/regress/remote/testharness_proxy.py','--timeout','90','shell','--allow-overlap',cmd], capture_output=True, timeout=timeout+15)
            out=(r.stdout+r.stderr).decode(errors='replace')
        except Exception as e:
            out=str(e)
        if 'completed rc=' in out or 'uart=' in out or len(out) > 30:
            if 'Broken pipe' not in out and 'reset' not in out:
                break
        time.sleep(5)
    keep=[l for l in out.splitlines() if l.strip() and 'proxy' not in l and 'mux' not in l and 'ssh' not in l.lower() and 'key' not in l]
    return chr(10).join(keep)

if __name__ == '__main__':
    script = open(sys.argv[1]).read()
    print(run(script)[:2500])
