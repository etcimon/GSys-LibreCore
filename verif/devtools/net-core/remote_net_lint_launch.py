import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script='''#!/bin/bash
set -euo pipefail
R=/opt/testharness/runs/hyp8-net-integ-build
cd "$R"
export TH_DATA_DIR="$R/data"
export TH_OUT_DIR="$R/output"
export TH_RUN_DIR="$R"
export TH_PROXY_TAG=hyp8-net-integ-build
export HYP8_RUNTIME_DIR=/opt/testharness/src/verilator-g6lc
export HYP8_RUNTIME_DIGEST=e900ec451629715860e4faffdce5127f5f118ddcaa433125b79f12d3cbb718f8
export HYP8_VERILATOR_DIR=/opt/testharness/src/verilator-g6lc
export HYP8_LINT_TIMEOUT=1800
nohup python3 -u scripts/run_hyp8_integration.py > output/manual-run.log 2>&1 </dev/null & echo $! > output/manual-run.pid
cat output/manual-run.pid
'''
enc=base64.b64encode(script.encode()).decode()
r=th.Remote(th.HOST);r.start_master()
p=r.run('echo '+enc+'|base64 -d >/tmp/netlint.sh; bash /tmp/netlint.sh',capture=True,check=False,timeout=15)
print(p.stdout,p.stderr[-200:]);r.close()
