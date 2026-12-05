import sys,base64,time
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
def push_chunked(local, remote):
    data=base64.b64encode(Path(local).read_bytes()).decode()
    tmp=remote+'.b64tmp'
    r.run('rm -f '+tmp,check=False,capture=True,timeout=10)
    n=0
    for i in range(0,len(data),6000):
        ch=data[i:i+6000]
        st=r.run("printf %s '"+ch+"' >> "+tmp,check=False,capture=True,timeout=10)
        if st.returncode: raise RuntimeError('chunk push failed '+st.stderr)
        n+=1
    st=r.run('base64 -d '+tmp+' > '+remote+' && rm -f '+tmp+' && sha256sum '+remote+' | cut -c1-16',check=False,capture=True,timeout=10)
    print('PUSHED',local,'chunks',n,'hash',st.stdout.strip())
try:
    st=r.run(f'''set -u
pkill -TERM -f '{RUN}/output/model' 2>/dev/null || true
pkill -TERM -f 'closure-mc-hpdpf4-hitmaxl2es.*hyp8-build-harness' 2>/dev/null || true
sleep 2
pkill -KILL -f '{RUN}/output/model' 2>/dev/null || true
echo UNPATCHED_BUILD_STOPPED
if [ -d {RUN}/output ]; then mv {RUN}/output {RUN}/output-unpatched-$(date +%s); echo OUTPUT_ROTATED; fi
mkdir -p {RUN}/output/model
''',check=False,capture=True,timeout=15)
    print(st.stdout)
    files=[
      ('.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf8.sv',SRC+'/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv'),
      ('.devin-tmp/g6lc64_hyp8_mc_config_pkg.hpdpf8.sv',SRC+'/core/include/g6lc64_hyp8_mc_config_pkg.sv'),
      ('.devin-tmp/g6lc_hpdcache_subsystem.mshrdepth.sv',SRC+'/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/g6lc_hpdcache_subsystem.sv'),
      ('.devin-tmp/g6lc_hpdcache_subsystem.mshrdepth.sv',SRC+'/core/cache_subsystem/g6lc_hpdcache_subsystem.sv'),
    ]
    for lp,rp in files: push_chunked(lp,rp)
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
finally:r.close()
