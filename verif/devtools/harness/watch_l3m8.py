import sys, time, subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    print(f'{time.strftime("%H:%M:%S")} {m}', flush=True)

def ssh(cmd, tries=3):
    for i in range(tries):
        try:
            r=th.Remote(th.HOST); r.start_master()
            try:
                st=r.run(cmd,check=False,capture=True,timeout=30)
                return st.stdout or ''
            finally:
                try: r.close()
                except Exception: pass
        except Exception:
            time.sleep(20)
    return ''

W2='hyp8-witness-hpdautopf-mshr12l3m8'
log('watcher start')
dl=time.time()+2.5*3600
built=False
while time.time()<dl:
    out=ssh(f'test -f /opt/testharness/runs/{W2}/output/model/Variane_testharness && echo READY || echo WAIT')
    if 'READY' in out:
        built=True; log('BINARY READY'); break
    # also detect harness death without binary
    procs=ssh('pgrep -cf "[h]yp8-build-harness" || echo 0')
    time.sleep(180)
if built:
    log('launching measurement')
    p=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',W2,'mc-directed-mshr16l3m8-t1','mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
        stdout=open('.devin-tmp/mshr16l3m8-directed.log','w'),stderr=subprocess.STDOUT)
    p.wait()
    log(f'measure done rc={p.returncode}')
    # follow-up: directed fix-validation for mc_multi_writer_line (closure carries store_unit fix)
    p2=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',W2,'mc-valid-mshr16l3m8-t1','mc_multi_writer_line'],
        stdout=open('.devin-tmp/mshr16l3m8-fixvalid.log','w'),stderr=subprocess.STDOUT)
    p2.wait()
    log(f'fix-valid done rc={p2.returncode}')
log('WATCHER_DONE')
