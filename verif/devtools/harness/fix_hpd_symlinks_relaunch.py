import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 M='/opt/testharness/runs/hyp8-witness-hpdautopf-hitmaxl2es/output/model'
 C='/opt/testharness/src/closure-mc-hpdpf4-hitmaxl2es'
 cmd=f'ln -sfn {C}/corev_apu {M}/corev_apu && ln -sfn {C}/verif {M}/verif && ls -ld {M}/corev_apu {M}/verif && setsid /opt/testharness/runs/hpdautopf-fastfinish.sh </dev/null >/dev/null 2>&1 & echo HPD_FASTFINISH_RELAUNCHED'
 st=r.run(cmd,check=False,capture=True,timeout=10)
 print('rc',st.returncode if hasattr(st,'returncode') else '?')
 print(st.stdout,st.stderr)
finally:r.close()
