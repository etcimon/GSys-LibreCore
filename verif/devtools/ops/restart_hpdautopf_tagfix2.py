import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-witness-hpdautopf-hitmaxl2es'
SRC='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST); r.start_master()
try:
    py=r'''
import os, signal, time
needle='/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model'
me=os.getpid(); victims=[]
for pid in filter(str.isdigit,os.listdir('/proc')):
    try: cmd=open(f'/proc/{pid}/cmdline','rb').read().decode('utf-8','replace').replace('\0',' ')
    except Exception: continue
    if needle in cmd: victims.append((int(pid),cmd[:160]))
print('VICTIMS',victims)
for pid,cmd in victims:
    if pid!=me:
        try: os.kill(pid,signal.SIGTERM)
        except ProcessLookupError: pass
time.sleep(1)
for pid,cmd in victims:
    if pid!=me and os.path.exists(f'/proc/{pid}'):
        try: os.kill(pid,signal.SIGKILL)
        except ProcessLookupError: pass
print('KILLED')
'''
    st=r.run("python3 - <<'EOS'\n"+py+"\nEOS",check=False,capture=True,timeout=20)
    print(st.stdout,st.stderr)
    st=r.run(f"cd {RUN}/output && if test -d model; then mv model model_unpatched_restart_$(date +%s); fi; mkdir -p model; echo MODEL_ROTATED2",check=False,capture=True,timeout=30)
    print(st.stdout,st.stderr)
    r.push(Path('.devin-tmp/hwpf_stride_wrapper.autopf.sv'),f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv')
    r.push(Path('.devin-tmp/hwpf_stride_wrapper.autopf.sv'),f'{SRC}/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv')
    st=r.run(f"grep -n 'arb_in_req\[i\].addr_tag' {SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/cache_subsystem/hpdcache/rtl/src/hwpf_stride/hwpf_stride_wrapper.sv | head -1",check=False,capture=True,timeout=10)
    print('VERIFY',st.stdout,st.stderr)
    st=r.run(f'cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo RESTARTED2',check=False,capture=True,timeout=15)
    print(st.stdout,st.stderr)
finally:r.close()
