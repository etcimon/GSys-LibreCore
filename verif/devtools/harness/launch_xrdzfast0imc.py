import os,subprocess
sha='fc9298a15e2fe4a6b715c59ef7c06b4f15f00b52c8d407e2b98815ff6855086b'
tag='hyp8-bootwitness-camref-openwrtinitxrdzfast0imc-800';maxcyc=800000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',tag,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={sha}','--env','HYP8_TOHOST=0','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',tag,sha)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
