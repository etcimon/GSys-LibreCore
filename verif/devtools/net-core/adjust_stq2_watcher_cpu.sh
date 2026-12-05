python3 - <<'PY'
from pathlib import Path
p=Path('/opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/watch_launch.py')
s=p.read_text()
s=s.replace("exe=['taskset','-c','2,5',*exe]","exe=['taskset','-c','3,4',*exe]")
needle="            env=dict(os.environ)\n"
insert="""            # Repurpose the two physical cores used by the much earlier
            # full-rootfs diagnostic while the short convergence witness runs.
            # SIGSTOP is reversible and the diagnostic remains intact.
            paused=[]
            try:
                import signal
                iw=json.loads((RUNS/'hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800'/'output'/'witness.json').read_text())
                ip=int(iw.get('pid',0))
                if ip:
                    os.kill(ip,signal.SIGSTOP)
                    paused.append(ip)
            except Exception as e:
                print('imcr8sf pause skipped',repr(e),flush=True)
"""
if 'paused=[]' not in s:
    s=s.replace(needle,insert+needle)
s=s.replace("'rtlFix':'store_buffer visibility + zicclsm flush completion visibility'","'rtlFix':'store_buffer visibility + zicclsm flush completion visibility','pausedImcr8sfPids':paused")
p.write_text(s)
print('cpu_line',[x.strip() for x in s.splitlines() if 'taskset' in x][0])
print('has_pause','paused=[]' in s)
PY
python3 -m py_compile /opt/testharness/runs/hyp8-bootwitness-camref-stqloopfix2mini64-200/output/watch_launch.py && echo py_compile_ok
