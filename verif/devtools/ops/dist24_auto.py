import sys, time, subprocess, os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    line=f'{time.strftime("%H:%M:%S")} {m}'
    print(line, flush=True)
    with open('.devin-tmp/dist24-auto.log','a') as f: f.write(line+'\n')

def ssh(cmd, tries=5):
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
            time.sleep(15)
    return ''

W='hyp8-witness-hpdautopf-mshr12l3m8d24'
log('dist24_auto start: waiting for build')
dl=time.time()+6*3600
while time.time()<dl:
    if 'BUILD_COMPLETE' in ssh(f"cat /opt/testharness/runs/{W}/results.json 2>/dev/null"):
        break
    time.sleep(180)
else:
    log('timeout waiting for build'); sys.exit(1)

log('build done; measuring with wedge-retry')
for attempt in range(1,4):
    tag=f'mc-directed-dist24-t{attempt}'
    log(f'launching measurement attempt {attempt} -> {tag}')
    p=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',W,tag,'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
        stdout=open(f'.devin-tmp/dist24-meas-a{attempt}.log','w'),stderr=subprocess.STDOUT)
    # wait for completion: poll for the write_read log to end (CPU time line) or scan wedge detection
    wd=False
    for _ in range(150):  # up to ~75min
        time.sleep(30)
        out=ssh(f"ls /opt/testharness/runs/{tag}/output/ 2>/dev/null")
        scan=ssh(f"cat /opt/testharness/runs/{tag}/output/mc_l3_stride_scan.log 2>/dev/null")
        if 'mc_l2_write_read.log' in out:
            wr=ssh(f"tail -5 /opt/testharness/runs/{tag}/output/mc_l2_write_read.log 2>/dev/null")
            if 'Wall clock' in wr:
                log(f'attempt {attempt}: measurement finished')
                break
        # wedge detection: scan log has hang dumps and no progress for a while -> kill and retry
        if scan.count('[hang]')>50 and 'tohost' not in scan:
            log(f'attempt {attempt}: scan wedge detected, killing for retry')
            ssh(f"pkill -f '{tag}' 2>/dev/null; pkill -f 'Variane_testharness' 2>/dev/null")
            wd=True
            time.sleep(10)
            break
    else:
        log(f'attempt {attempt}: poll timeout')
    try: p.kill()
    except Exception: pass
    # check if scan completed this attempt
    scan=ssh(f"cat /opt/testharness/runs/{tag}/output/mc_l3_stride_scan.log 2>/dev/null")
    if 'tohost' in scan and '[hang]' not in scan[-2000:]:
        log(f'attempt {attempt}: scan COMPLETED - success')
        break
    log(f'attempt {attempt}: scan incomplete/wedged, retrying' if attempt<3 else f'attempt {attempt}: final attempt failed')
log('dist24_auto done')
