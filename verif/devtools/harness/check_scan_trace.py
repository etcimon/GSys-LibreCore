import sys,re
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]
r=th.Remote(th.HOST); r.start_master()
cmd=f"""cd /opt/testharness/runs/{TAG}/output 2>/dev/null || exit 0
printf 'TRACE_STAT '; stat -c '%s %y' trace_rvfi_hart_00.dasm 2>/dev/null
printf 'TRACE_TAIL
'; tail -5 trace_rvfi_hart_00.dasm 2>/dev/null | cut -c1-220
printf 'SCAN_KEY
'; grep -E 'mc-cache|SUCCESS|FAILED|program exit|cycle budget' mc_l3_stride_scan.log 2>/dev/null | tail -10 | cut -c1-240"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
