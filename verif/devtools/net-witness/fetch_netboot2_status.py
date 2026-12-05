import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''R=/opt/testharness/runs/hyp8-net-netboot2-pgo-build/output; grep -E '\"status\"|\"rc\"|modelSha256' $R/results.json 2>/dev/null | head -12; ls -l $R/model/Variane_testharness 2>&1; tail -15 $R/model/build.log 2>/dev/null; echo procs; ps -eo pid,etime,cmd | grep 'output/model' | grep netboot2 | grep -v grep | head'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
