import subprocess,os
cmd=['python3','verif/regress/remote/testharness_proxy.py','py','--tag','hyp8-integ-poshead-iqkill','--data','.devin-tmp/closure-poshead','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_RUNTIME_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/runtime','--env','HYP8_RUNTIME_DIGEST=1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4','--env','HYP8_VERILATOR_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo','verif/regress/remote/run_hyp8_integration.py']
env=dict(os.environ); env.pop('SSH_AUTH_SOCK',None); env.pop('SSH_AGENT_PID',None)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
