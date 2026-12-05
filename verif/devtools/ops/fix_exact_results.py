import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="echo INT; cat /opt/testharness/runs/hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0/results.json 2>/dev/null; echo OUT; cat /opt/testharness/runs/hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0/output/results.json 2>/dev/null; echo REF; cat /opt/testharness/runs/hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0/output/results.json 2>/dev/null | head -30; echo SCRIPT; sed -n '160,210p' /opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1/scripts/run_hyp8_mc_directed.py"
 st=r.run(cmd,check=False,capture=True,timeout=15)
 print(st.stdout); print('ERR',st.stderr)
finally:r.close()
