import sys, time, subprocess, base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    print(f'{time.strftime("%H:%M:%S")} {m}', flush=True)

def ssh(cmd, tries=4):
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

W='hyp8-witness-hpdautopf-mshr12l3m8d24'
C='closure-mc-hpdautopf-mshr12l3m8d24'
log('waiting for l3m8 watcher to finish')
dl=time.time()+5*3600
while time.time()<dl:
    try:
        if 'WATCHER_DONE' in open('.devin-tmp/watch-l3m8.log').read(): break
    except Exception: pass
    time.sleep(240)
log('l3m8 chain done, launching dist24 build')
s=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/{W}/output/model
exec >/opt/testharness/runs/{W}/output/build_driver.log 2>&1
cd /opt/testharness/src/{C}
export CVA6_REPO_DIR=/opt/testharness/src/{C}
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR=$VLT_HOME
export VERILATOR_ROOT=$VLT_HOME/runtime
export SOFT_LADDER_VERLIB=/opt/testharness/runs/{W}/output/model
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_VLT_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_THREADS=4
export SOFT_LADDER_BUILD_JOBS=4
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo BUILD_COMPLETE > /opt/testharness/runs/{W}/results.json
'''
b64=base64.b64encode(s.encode()).decode()
run=f'/opt/testharness/runs/{W}'
ssh(f'mkdir -p {run}/output/model && echo {b64} | base64 -d > {run}/launch.sh && chmod +x {run}/launch.sh && (setsid nohup bash {run}/launch.sh > {run}/launch_out.log 2>&1 < /dev/null &) && echo LAUNCHED')
log('build launched, waiting for binary')
built=False
dl=time.time()+2.5*3600
while time.time()<dl:
    if 'READY' in ssh(f'test -f {run}/output/model/Variane_testharness && echo READY'):
        built=True; log('BINARY READY'); break
    time.sleep(180)
if built:
    p=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',W,'mc-directed-dist24-t1','mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
        stdout=open('.devin-tmp/dist24-directed.log','w'),stderr=subprocess.STDOUT)
    p.wait()
    log(f'measure done rc={p.returncode}')
log('WATCHER_DONE')
