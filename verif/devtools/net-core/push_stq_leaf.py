import sys, base64
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def push_chunked(r, local, remote, chunk=6000):
    data=base64.b64encode(Path(local).read_bytes()).decode()
    # first chunk overwrites, rest append
    ok=True
    for i in range(0,len(data),chunk):
        part=data[i:i+chunk]
        op='>' if i==0 else '>>'
        st=r.run(f'echo {part} {op} {remote}.b64',check=False,capture=True,timeout=20)
        if st.returncode!=0:
            print(f'chunk fail at {i}:',st.stderr[-150:]); ok=False; break
    if ok:
        st=r.run(f'base64 -d {remote}.b64 > {remote} && rm {remote}.b64 && echo OK $(wc -c < {remote})',check=False,capture=True,timeout=20)
        print(remote.split('/')[-1],st.stdout.strip()[:80])
    return ok

push_files = [
  ('core/store_unit.sv', 'core/store_unit.sv'),
  ('core/amo_buffer.sv', 'core/amo_buffer.sv'),
  ('verif/tb/core/tb_g6lc_stq_cancel_ptw.sv', 'verif/tb/core/tb_g6lc_stq_cancel_ptw.sv'),
]
r=th.Remote(th.HOST); r.start_master()
try:
    closure='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
    root='/tmp/g6lc-stq-leaf'
    st=r.run(f'''rm -rf {root} && mkdir -p {root}/core/include {root}/core/ooo {root}/verif/tb/core &&
for f in core/include/config_pkg.sv core/include/g6lc64_ooo_config_pkg.sv core/include/riscv_pkg.sv core/include/ariane_pkg.sv core/ooo/g6lc_ooo_pkg.sv core/lsu_bypass.sv core/store_buffer.sv core/cva6_fifo_v3.sv core/amo_buffer.sv; do
  if test -f {closure}/$f; then cp {closure}/$f {root}/$f; else echo MISSING-$f; fi
done; echo COPYDONE''',check=False,capture=True,timeout=60)
    print('copy:',st.stdout.strip()[-200:])
    for local,rel in push_files:
        push_chunked(r,local,f'{root}/{rel}')
    st=r.run(f'grep -c "sb_live_i" {root}/core/store_unit.sv; grep -c "S6\|sb_live" {root}/verif/tb/core/tb_g6lc_stq_cancel_ptw.sv',check=False,capture=True,timeout=15)
    print('verify:',st.stdout.strip())
finally:
    r.close()
