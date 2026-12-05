import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''for R in /opt/testharness/runs/hyp8-integ-poshead-camref2/output /opt/testharness/runs/hyp8-integ-poshead-camref2-stqloopfix2/output; do echo ===$R; grep -E '"verilator"|runtimeVerilated|verilatorBin|compilerPgo|"rc"|modelSha256' $R/results.json 2>/dev/null | head -30; grep -m1 '\[hyp8-build\] verilator' $R/build-harness.log 2>/dev/null; done'''
p=r.run(cmd,capture=True,check=False,timeout=15)
print(p.stdout);r.close()
