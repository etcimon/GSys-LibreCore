import sys, time, subprocess, os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

WITNESS='hyp8-witness-hpdautopf-mshr12'
RUNTAG='mc-directed-mshr12-t1'
print(f'WATCH {WITNESS}', flush=True)
deadline = time.time() + 3*3600
r = th.Remote(th.HOST); r.start_master()
try:
    while time.time() < deadline:
        try:
            st = r.run(f'grep -l BUILD_COMPLETE /opt/testharness/runs/{WITNESS}/results.json 2>/dev/null && echo READY || echo WAIT; tail -c 300 /opt/testharness/runs/{WITNESS}/output/build_driver.log 2>/dev/null | tail -2', check=False, capture=True, timeout=25)
            out = st.stdout or ''
        except Exception as e:
            out = f'SSH_ERR {e}'
        state = 'READY' if 'READY' in out else 'WAIT'
        print(f'{time.strftime("%H:%M:%S")} {state} {out.strip()[-120:]}', flush=True)
        if state == 'READY':
            break
        time.sleep(120)
finally:
    try: r.close()
    except Exception: pass
if state != 'READY':
    print('WATCH_TIMEOUT', flush=True); sys.exit(1)
print('BUILD READY, launching composite measurement', flush=True)
p = subprocess.Popen(['python', '.devin-tmp/run_directed_model.py', WITNESS, RUNTAG, 'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
                     stdout=open('.devin-tmp/mshr12-directed.log','w'), stderr=subprocess.STDOUT)
print(f'MEASURE_PID {p.pid}', flush=True)
p.wait()
print(f'MEASURE_DONE rc={p.returncode}', flush=True)
