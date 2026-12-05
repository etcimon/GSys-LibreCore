import sys, time, subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    print(f'{time.strftime("%H:%M:%S")} {m}', flush=True)

def launch_build(witness, closure):
    script=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/{witness}/output/model
exec >/opt/testharness/runs/{witness}/output/build_driver.log 2>&1
cd /opt/testharness/src/{closure}
export CVA6_REPO_DIR=/opt/testharness/src/{closure}
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR=$VLT_HOME
export VERILATOR_ROOT=$VLT_HOME/runtime
export SOFT_LADDER_VERLIB=/opt/testharness/runs/{witness}/output/model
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
echo BUILD_COMPLETE > /opt/testharness/runs/{witness}/results.json
'''
    import base64
    b64=base64.b64encode(script.encode()).decode()
    r=th.Remote(th.HOST); r.start_master()
    try:
        run=f'/opt/testharness/runs/{witness}'
        # clean stale results and old binary so detection is fresh
        st=r.run(f'rm -f {run}/results.json {run}/output/model/Variane_testharness; mkdir -p {run} && echo {b64} | base64 -d > {run}/launch.sh && chmod +x {run}/launch.sh && (setsid nohup bash {run}/launch.sh > {run}/launch_out.log 2>&1 < /dev/null &) && sleep 2 && pgrep -f {witness}/launch.sh >/dev/null && echo LAUNCHED',check=False,capture=True,timeout=30)
        out=(st.stdout or '').strip()
        log(f'build launch {witness}: {out[-80:]}')
        return 'LAUNCHED' in out
    finally:
        r.close()

def wait_build(witness, timeout_h=2.5):
    dl=time.time()+timeout_h*3600
    r=th.Remote(th.HOST); r.start_master()
    try:
        while time.time()<dl:
            try:
                st=r.run(f'test -f /opt/testharness/runs/{witness}/results.json && grep -q BUILD_COMPLETE /opt/testharness/runs/{witness}/results.json && echo READY || echo WAIT',check=False,capture=True,timeout=25)
                if 'READY' in (st.stdout or ''):
                    log(f'{witness} BUILD READY')
                    return True
            except Exception as e:
                log(f'ssh err {type(e).__name__}')
            time.sleep(150)
    finally:
        try: r.close()
        except Exception: pass
    log(f'{witness} build TIMEOUT')
    return False

def measure(witness, runtag):
    log(f'measuring {witness}')
    p=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',witness,runtag,'mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
        stdout=open(f'.devin-tmp/{runtag}.log','w'),stderr=subprocess.STDOUT)
    p.wait()
    log(f'measure done {witness} rc={p.returncode}')

# phase 1: mshr16 (dirs still named mshr12)
W1='hyp8-witness-hpdautopf-mshr12'
C1='closure-mc-hpdautopf-mshr12'
W2='hyp8-witness-hpdautopf-mshr12l3m8'
C2='closure-mc-hpdautopf-mshr12l3m8'

if launch_build(W1,C1):
    if wait_build(W1):
        measure(W1,'mc-directed-mshr16-t1')
        # phase 2 chained after measurement so measurement gets full cpu first
        if launch_build(W2,C2):
            if wait_build(W2):
                measure(W2,'mc-directed-mshr16l3m8-t1')
log('MASTER_CHAIN_DONE')
