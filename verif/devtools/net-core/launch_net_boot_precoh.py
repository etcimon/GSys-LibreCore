import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''set -e; R=/opt/testharness/runs/hyp8-net-boot-precoh; mkdir -p $R; M=/opt/testharness/runs/hyp8-net-current-pgo-build/output/model/Variane_testharness; F=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf; test -x $M; test -f $F; cd $R; nohup $M +tohost_addr=0 +debug_disable +max-cycles=800000000 +time_out=800000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats $F > run-hyp8.log 2>&1 < /dev/null & echo $! > sim.pid; echo BOOTPID=$(cat sim.pid); sleep 2; ps -o pid,etime,pcpu,cmd -p $(cat sim.pid); tail -5 run-hyp8.log'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);print(p.stderr);r.close()
