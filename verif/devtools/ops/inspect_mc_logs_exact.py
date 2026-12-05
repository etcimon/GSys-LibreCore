import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]
r=th.Remote(th.HOST); r.start_master()
cmd=f"""cd /opt/testharness/runs/{TAG}/output 2>/dev/null || exit 0
printf 'FILES
'; ls -lh *.log 2>/dev/null
printf 'SCAN_TAIL
'; tail -12 mc_l3_stride_scan.log 2>/dev/null | cut -c1-220
printf 'WRITE_TAIL
'; tail -12 mc_l2_write_read.log 2>/dev/null | cut -c1-220
printf 'PROC
'; ps -eo pid,etime,cmd | grep -E 'g6lc_testharness|run_hyp8_mc_directed' | grep -v grep | head -8"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
