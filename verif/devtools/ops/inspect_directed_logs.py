import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'mc-directed-wfifo-t1'
r=th.Remote(th.HOST); r.start_master()
cmd=f"""cd /opt/testharness/runs/{TAG}/output 2>/dev/null || exit 0
ls -l *.log trace_rvfi_hart_00.dasm trace_hart_0.dasm 2>/dev/null
stat -c 'MTIME %y' trace_rvfi_hart_00.dasm 2>/dev/null
echo SCAN_TAIL
tail -30 mc_l3_stride_scan.log 2>/dev/null | cut -c1-240
echo WRITE_TAIL
tail -20 mc_l2_write_read.log 2>/dev/null | cut -c1-240
echo LAST_RVFI
tail -3 trace_rvfi_hart_00.dasm 2>/dev/null | cut -c1-220"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout[-1800:])
r.close()
