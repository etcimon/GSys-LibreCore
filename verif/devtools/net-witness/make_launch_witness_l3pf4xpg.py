from pathlib import Path
base=Path('.devin-tmp/prepare_witness_l3pf4.py').read_text()
s=base
s=s.replace("TAG = 'hyp8-witness-l3pf4'","TAG = 'hyp8-witness-l3pf4xpg'")
s=s.replace("SRC = '/opt/testharness/src/closure-mc-l3pf4'","SRC = '/opt/testharness/src/closure-mc-l3pf4xpg'")
s=s.replace("BASE = '/opt/testharness/src/closure-mc-l3pf-r704fix'","BASE = '/opt/testharness/src/closure-mc-l3pf4'")
s=s.replace(" 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',\n]"," 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',\n 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_pf.sv',\n 'corev_apu/l2_cache/g6lc_l2_pf.sv',\n]")
s=s.replace('run704 fixes + W FIFO + L3 PF dist4/maxout4/quiet2 + PF starvation telemetry','run704 fixes + W FIFO + L3 PF dist4/maxout4/quiet2 + starvation telemetry + cross-page continuation')
s=s.replace('export SOFT_LADDER_BUILD_JOBS=6','export SOFT_LADDER_BUILD_JOBS=4')
s=s.replace("    print(f'PREPARED {TAG}; launch with: cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 &')\nfinally:\n    r.close()","    st = r.run(f'chmod +x {RUN}/launch.sh && cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 & echo LAUNCH_PID=$!', check=False, capture=True, timeout=30)\n    print(st.stdout)\n    if st.returncode != 0:\n        raise SystemExit(f'launch failed rc={st.returncode}: {st.stderr}')\nfinally:\n    r.close()\nprint(f'LAUNCHED {TAG}')")
Path('.devin-tmp/prepare_launch_witness_l3pf4xpg.py').write_text(s)
print('written launcher')
