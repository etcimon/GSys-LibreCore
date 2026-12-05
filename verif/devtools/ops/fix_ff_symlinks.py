import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 M='/opt/testharness/runs/hyp8-witness-hitmaxl2esff-l2pfevict-l3d8q0/output/model'
 C='/opt/testharness/src/closure-mc-hitmaxl2esff-l2pfevict-l3d8q0'
 st=r.run(f'ln -sfn {C}/corev_apu {M}/corev_apu; ln -sfn {C}/verif {M}/verif; ls -ld {M}/corev_apu {M}/verif',check=False,capture=True,timeout=10)
 print(st.stdout,st.stderr)
finally:r.close()
