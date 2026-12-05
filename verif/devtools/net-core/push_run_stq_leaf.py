import sys, base64
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def push_chunked(r, local, remote, chunk=6000):
    data=base64.b64encode(Path(local).read_bytes()).decode()
    for i in range(0,len(data),chunk):
        part=data[i:i+chunk]
        op='>' if i==0 else '>>'
        st=r.run(f'echo {part} {op} {remote}.b64',check=False,capture=True,timeout=20)
        if st.returncode!=0:
            print(f'chunk fail {local} at {i}'); return False
    st=r.run(f'base64 -d {remote}.b64 > {remote} && rm {remote}.b64',check=False,capture=True,timeout=20)
    return st.returncode==0

files = [
  'core/include/config_pkg.sv',
  'core/include/g6lc64_ooo_config_pkg.sv',
  'core/include/riscv_pkg.sv',
  'core/include/ariane_pkg.sv',
  'core/ooo/g6lc_ooo_pkg.sv',
  'core/lsu_bypass.sv',
  'core/store_buffer.sv',
  'core/cva6_fifo_v3.sv',
]
root='/tmp/g6lc-stq-leaf'
r=th.Remote(th.HOST); r.start_master()
try:
    r.run(f'mkdir -p {root}/core/include {root}/core/ooo',check=False,capture=True,timeout=15)
    allok=True
    for f in files:
        if not Path(f).exists():
            print('LOCAL MISSING:',f); allok=False; continue
        if push_chunked(r,f,f'{root}/{f}'):
            print('pushed',f.split('/')[-1])
        else:
            print('FAIL',f); allok=False
    if allok:
        print('ALL_FILES_PUSHED')
finally:
    r.close()
