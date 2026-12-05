import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='mc-valid-hitmaxl2es-t3'; RUN=f'/opt/testharness/runs/{TAG}'
r=th.Remote(th.HOST);r.start_master()
try:
 cmd=f'''
set -e
if [ -d {RUN}/data/custom ]; then
  cp -a {RUN}/data/custom/. {RUN}/data/
  rm -rf {RUN}/data/custom
fi
ls {RUN}/data/common/link_verilator.ld {RUN}/data/multicore/mc_shared_line_quiet.S
grep -n 'equ D0' {RUN}/data/multicore/mc_shared_line_quiet.S
cd {RUN}; setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo T3_RELAUNCHED
'''
 st=r.run(cmd,check=False,capture=True,timeout=15)
 print(st.stdout,st.stderr)
finally:r.close()
