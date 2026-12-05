import sys, time, subprocess
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def log(m):
    print(f'{time.strftime("%H:%M:%S")} {m}', flush=True)

# wait for the mshr16 measurement run to finish (run dir results or sims gone), then build+measure l3m8
W2='hyp8-witness-hpdautopf-mshr12l3m8'
C2='closure-mc-hpdautopf-mshr12l3m8'

def sims_running():
    r=th.Remote(th.HOST); r.start_master()
    try:
        st=r.run('pgrep -f "mc-directed-mshr16-t1" | grep -c . ; pgrep -af "Variane.*mshr12/output" | grep -c .',check=False,capture=True,timeout=25)
        nums=[int(x) for x in (st.stdout or '0\n0').split()[:2] if x.strip().isdigit()]
        return sum(nums) if nums else 0
    except Exception:
        return 1
    finally:
        try: r.close()
        except Exception: pass

log('waiting for mshr16 measurement to finish')
time.sleep(600)
while sims_running() > 0:
    log('mshr16 measurement still running')
    time.sleep(180)
log('mshr16 measurement done, launching l3m8 build')
import base64
script=open('.devin-tmp/launch_mshr12.sh').read() if False else None
# reuse master chain's launch script pattern
def launch_build():
    s=f'''#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/{W2}/output/model
exec >/opt/testharness/runs/{W2}/output/build_driver.log 2>&1
cd /opt/testharness/src/{C2}
export CVA6_REPO_DIR=/opt/testharness/src/{C2}
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR=$VLT_HOME
export VERILATOR_ROOT=$VLT_HOME/runtime
export SOFT_LADDER_VERLIB=/opt/testharness/runs/{W2}/output/model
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
echo BUILD_COMPLETE > /opt/testharness/runs/{W2}/results.json
'''
    b64=base64.b64encode(s.encode()).decode()
    r=th.Remote(th.HOST); r.start_master()
    try:
        run=f'/opt/testharness/runs/{W2}'
        st=r.run(f'rm -rf {run}/output/model {run}/results.json; mkdir -p {run}/output/model && echo {b64} | base64 -d > {run}/launch.sh && chmod +x {run}/launch.sh && (setsid nohup bash {run}/launch.sh > {run}/launch_out.log 2>&1 < /dev/null &) && sleep 2 && pgrep -f "{W2}/launch" >/dev/null && echo LAUNCHED',check=False,capture=True,timeout=30)
        log(f'l3m8 build launch: {(st.stdout or "").strip()[-60:]}')
    finally:
        r.close()

launch_build()
# wait for build then measure
dl=time.time()+2.5*3600
built=False
r=th.Remote(th.HOST); r.start_master()
try:
    while time.time()<dl:
        try:
            st=r.run(f'test -f /opt/testharness/runs/{W2}/results.json && grep -q BUILD_COMPLETE /opt/testharness/runs/{W2}/results.json && echo READY || echo WAIT',check=False,capture=True,timeout=25)
            if 'READY' in (st.stdout or ''):
                built=True; log('l3m8 BUILD READY'); break
        except Exception as e:
            log(f'ssh err')
        time.sleep(150)
finally:
    try: r.close()
    except Exception: pass
if built:
    p=subprocess.Popen(['python','.devin-tmp/run_directed_model.py',W2,'mc-directed-mshr16l3m8-t1','mc_boot_sanity mc_l3_stride_scan mc_l2_write_read'],
        stdout=open('.devin-tmp/mshr16l3m8-directed.log','w'),stderr=subprocess.STDOUT)
    p.wait()
    log(f'l3m8 measure done rc={p.returncode}')
log('CHAIN_L3M8_DONE')
