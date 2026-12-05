import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd='''set -u
kill -TERM -3586242 -3586673 2>/dev/null || true
sleep 2
if [ -d /opt/testharness/runs/mc-directed-hitmaxl2esff-t1 ] && [ ! -d /opt/testharness/runs/mc-directed-hitmaxl2esff-dup ]; then mv /opt/testharness/runs/mc-directed-hitmaxl2esff-t1 /opt/testharness/runs/mc-directed-hitmaxl2esff-dup; fi
echo FF_DUPLICATE_RUN_PRESERVED
'''
 st=r.run(cmd,check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
