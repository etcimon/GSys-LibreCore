import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
    # Preserve the invalid in-flight build output before replacing it.
    st=r.run(f'''set -u
if ps -eo cmd | grep -F '{RUN}/output/model' | grep -v grep >/dev/null; then
  pkill -TERM -f '{RUN}/output/model' 2>/dev/null || true
  sleep 2
  pkill -KILL -f '{RUN}/output/model' 2>/dev/null || true
  echo INVALID_BUILD_STOPPED
else
  echo INVALID_BUILD_NOT_RUNNING
fi
if [ -d {RUN}/output ] && [ ! -d {RUN}/output-badmshrdepth ]; then mv {RUN}/output {RUN}/output-badmshrdepth; echo OUTPUT_PRESERVED; fi
mkdir -p {RUN}/output/model
''',check=False,capture=True,timeout=15)
    print(st.stdout)
    # Push witness-only config and HPDCACHE subsystem artifacts.
    for rel,local in [
      ('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv','.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf8.sv'),
      ('core/include/g6lc64_hyp8_mc_config_pkg.sv','.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf8.sv'),
      ('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_subsystem.sv','.devin-tmp/g6lc_hpdcache_subsystem.mshrdepth.sv'),
      ('core/cache_subsystem/g6lc_hpdcache_subsystem.sv','.devin-tmp/g6lc_hpdcache_subsystem.mshrdepth.sv'),
    ]:
        lp=Path(local)
        rp=f'{SRC}/{rel}'
        try:
            r.push(lp,rp)
            print('PUSHED',local,'->',rel)
        except Exception as e:
            print('PUSH_FAILED',rel,e)
    st=r.run(f'''set -u
grep -n -E 'DcacheMshrDepth|MemTidWidth' {SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv | head -5
grep -n -E 'mshr_depth|mshrSets =' {SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_subsystem.sv | head -8
cd {RUN}
setsid ./launch-cohfix.sh </dev/null >/dev/null 2>&1 &
echo MSHRDEPTH_BUILD_LAUNCHED
setsid /opt/testharness/runs/hpdautopf-pmu-watcher.sh </dev/null >/dev/null 2>&1 &
echo PMU_WATCHER_RELAUNCHED
''',check=False,capture=True,timeout=15)
    print(st.stdout)
    if st.stderr: print('STDERR',st.stderr)
finally:
    r.close()
