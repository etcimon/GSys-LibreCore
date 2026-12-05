import sys, base64
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
    data=base64.b64encode(Path('core/include/config_pkg.sv').read_bytes()).decode()
    root='/tmp/g6lc-stq-leaf'
    r.run(f'rm -f {root}/core/include/config_pkg.sv.b64',check=False,capture=True,timeout=10)
    fail=0
    for i in range(0,len(data),4000):
        part=data[i:i+4000]
        op='>>'
        st=r.run(f'echo {part} {op} {root}/core/include/config_pkg.sv.b64',check=False,capture=True,timeout=20)
        if st.returncode!=0:
            fail+=1
            if fail>3: print('too many failures at',i); break
    st=r.run(f'base64 -d {root}/core/include/config_pkg.sv.b64 > {root}/core/include/config_pkg.sv && rm {root}/core/include/config_pkg.sv.b64 && cmp -s {root}/core/include/config_pkg.sv /dev/null; echo sz $(wc -c < {root}/core/include/config_pkg.sv)',check=False,capture=True,timeout=20)
    print('config_pkg:',st.stdout.strip(), 'local size:',Path('core/include/config_pkg.sv').stat().st_size)
finally:
    r.close()
