import sys, time, subprocess
sys.path.insert(0,'verif/regress/remote')
sys.path.insert(0,'.devin-tmp')
import testharness_proxy as th

# chain: wait for mshr12 build to finish -> launch mshr12l3m8 build -> wait -> launch measurement
SRCW='hyp8-witness-hpdautopf-mshr12'
WITNESS='hyp8-witness-hpdautopf-mshr12l3m8'
SRCC='/opt/testharness/src/closure-mc-hpdautopf-mshr12l3m8'
RUNTAG='mc-directed-mshr12l3m8-t1'
print(f'CHAIN WATCH {SRCW} -> build {WITNESS}', flush=True)
deadline = time.time() + 6*3600
r = th.Remote(th.HOST); r.start_master()

def wait_build(tag, timeout_h):
    dl = time.time() + timeout_h*3600
    while time.time() < dl:
        try:
            st = r.run(f'grep -l BUILD_COMPLETE /opt/testharness/runs/{tag}/results.json 2>/dev/null && echo READY || echo WAIT', check=False, capture=True, timeout=25)
            if 'READY' in (st.stdout or ''):
                return True
        except Exception as e:
            print(f'ssh err {e}', flush=True)
        time.sleep(120)
    return False

try:
    if not wait_build(SRCW, 2):
        print('SRCW timeout', flush=True); sys.exit(1)
    print('mshr12 build done, launching l3m8 build', flush=True)
    # push launch script (reuse the mshr12 one with paths substituted)
    st = r.run(f"sed 's/mshr12/mshr12l3m8/g; s|closure-mc-hpdautopf-mshr12l3m8|closure-mc-hpdautopf-mshr12l3m8|' /opt/testharness/runs/hyp8-witness-hpdautopf-mshr12/launch.sh > /tmp/launch_l3m8.sh 2>/dev/null; mkdir -p /opt/testharness/runs/{WITNESS} && cp /tmp/launch_l3m8.sh /opt/testharness/runs/{WITNESS}/launch.sh && chmod +x /opt/testharness/runs/{WITNESS}/launch.sh && (setsid nohup bash /opt/testharness/runs/{WITNESS}/launch.sh > /opt/testharness/runs/{WITNESS}/launch_out.log 2>&1 < /dev/null &) && sleep 2 && pgrep -f {WITNESS}/launch.sh >/dev/null && echo BUILD_LAUNCHED", check=False, capture=True, timeout=30)
    print(st.stdout.strip()[-150:], flush=True)
    if not wait_build(WITNESS, 2):
        print('l3m8 build timeout', flush=True); sys.exit(1)
    print('l3m8 build done, launching measurement', flush=True)
finally:
    try: r.close()
    except Exception: pass
p = subprocess.Popen(['python', '.devin-tmp/run_directed_model.py', WITNESS, RUNTAG, 'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
                     stdout=open('.devin-tmp/mshr12l3m8-directed.log','w'), stderr=subprocess.STDOUT)
print(f'MEASURE_PID {p.pid}', flush=True)
p.wait()
print(f'MEASURE_DONE rc={p.returncode}', flush=True)
