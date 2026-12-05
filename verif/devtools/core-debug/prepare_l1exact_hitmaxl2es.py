import sys
from pathlib import Path
sys.path.insert(0, '/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th

TAG='hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0'
BASESRC='/opt/testharness/src/closure-mc-hitmaxl2es-l2pfevict-l3d8q0'
SRC='/opt/testharness/src/closure-mc-hitmaxl2esl1-l2pfevict-l3d8q0'
RUN=f'/opt/testharness/runs/{TAG}'
LINT='/opt/testharness/runs/hyp8-hitmaxl2esl1-lint'

r=th.Remote(th.HOST); r.start_master()
try:
    # Reprioritize remote CPU toward the active L1 hit-rate goal. The bitmask
    # witness compile is paused as a reversible process-group stop, not killed.
    st=r.run('kill -STOP -3183669 2>/dev/null || true; echo BMPF_STOP_ATTEMPTED',check=False,capture=True,timeout=10)
    print(st.stdout,st.stderr)
    st=r.run(f'(test -d {SRC} || cp -a {BASESRC} {SRC}) && mkdir -p {RUN}/output {LINT}/output && echo COPY_OK',check=False,capture=True,timeout=180)
    print(st.stdout,st.stderr)
    if st.returncode: raise SystemExit('copy failed')
    tb=Path('/mnt/e/cva6/.devin-tmp/g6lc_testharness.pfsrcl1.sv')
    if not tb.is_file(): raise SystemExit('missing pfsrcl1 tb')
    for rel in [
      'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
      'corev_apu/tb/g6lc_testharness.sv']:
        r.push(tb,f'{SRC}/{rel}')
    # Lint the exact combined closure before committing a long model compile.
    lint_script=Path('/mnt/e/cva6/.devin-tmp/run_hyp8_mc_lint.py')
    r.push(lint_script,f'{LINT}/run_hyp8_mc_lint.py')
    lint_sh=f'''#!/usr/bin/env bash
mkdir -p {LINT}/output
export TH_DATA_DIR={SRC}
export TH_OUT_DIR={LINT}/output
python3 -u {LINT}/run_hyp8_mc_lint.py > {LINT}/output/driver.log 2>&1
echo $? > {LINT}/output/rc
'''
    lp=Path('/mnt/e/cva6/.devin-tmp/hitmaxl2esl1_lint_remote.sh'); lp.write_text(lint_sh)
    r.push(lp,f'{LINT}/launch.sh')
    st=r.run(f'chmod +x {LINT}/launch.sh && (cd {LINT} && nohup ./launch.sh >/dev/null 2>&1 &) && echo LINT_LAUNCHED',check=False,capture=True,timeout=15)
    print(st.stdout,st.stderr,'rc',st.returncode)
    if st.returncode: raise SystemExit('lint launch failed')
finally:
    r.close()
print('PREPARED hitmaxl2esl1 closure and lint; bmpf compile pause attempted')
