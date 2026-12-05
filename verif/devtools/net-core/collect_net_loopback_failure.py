import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''R=/opt/testharness/runs/hyp8-net-loopback-build/output
echo SUMMARY; cat /opt/testharness/runs/hyp8-net-loopback-build/output/summary.json 2>/dev/null | head -40
echo SCRIPTLOG; cat /opt/testharness/runs/hyp8-net-loopback-build/output/run_hyp8_integration.log 2>/dev/null | tail -100
echo RESULTS; cat $R/results.json 2>/dev/null | head -120
echo BUILDLOG; ls $R/*build*log $R/model/*.log 2>/dev/null; for f in $R/build.log $R/verilate.log $R/model-build.log $R/hyp8-build.log; do test -f $f && { echo ===$f; tail -80 $f; }; done'''
p=r.run(cmd,capture=True,check=False,timeout=20)
print(p.stdout);r.close()
