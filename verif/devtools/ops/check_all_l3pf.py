import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""echo '---directed'; ls -l /opt/testharness/runs/mc-directed-l3pf-r704fix/output/mc_l3_stride_scan.log /opt/testharness/runs/mc-directed-l3pf-r704fix/output/mc-directed-results.json 2>/dev/null; tail -100 /opt/testharness/runs/mc-directed-l3pf-r704fix/output/trace_rvfi_hart_00.dasm 2>/dev/null | grep -o '@[0-9][0-9]*' | tail -1; echo '---builds'; for t in hyp8-witness-l3pf-wfifo hyp8-witness-l3pf2; do echo ===$t; ls -l /opt/testharness/runs/$t/output/model/Variane_testharness 2>/dev/null || echo no_binary; tail -3 /opt/testharness/runs/$t/output/build_driver.log 2>/dev/null; done; echo '---procs'; ps -eo pid,etime,pcpu,args | grep -E 'verilator_bin|mc_l3_stride_scan|mc_l2_write_read|hyp8-witness-l3pf-r704fix/output/model' | grep -v grep | head -12"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-500:])
r.close()
