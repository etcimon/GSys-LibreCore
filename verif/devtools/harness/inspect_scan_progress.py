import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]
r=th.Remote(th.HOST); r.start_master()
cmd=f"""cd /opt/testharness/runs/{TAG}/output 2>/dev/null || exit 0
printf 'CYCPROG_LAST
'; grep '\[cycprog\]' mc_l3_stride_scan.log 2>/dev/null | tail -8
printf 'KEY_LAST
'; grep -E 'mc-cache|l3_pf|SUCCESS|FAILED|program exit|cycle budget|\[hang\]' mc_l3_stride_scan.log 2>/dev/null | tail -20 | cut -c1-240
printf 'LINES_BYTES
'; wc -l -c mc_l3_stride_scan.log 2>/dev/null"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
