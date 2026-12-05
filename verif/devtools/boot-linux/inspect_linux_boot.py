import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
base='/opt/testharness/runs/hyp8-net-netboot2-linuxboot/output'
cmd=f'''echo PROC; ps -o pid,etime,pcpu,pmem,stat,cmd -p 2352109 2>/dev/null || true
echo CYCLE; grep -a "\[[0-9][0-9]*\]" {base}/run-hyp8.log 2>/dev/null | tail -1 | sed -n "s/^\[\([0-9]*\)\].*/cycle=\1/p"
echo UARTTAIL; tail -c 2500 {base}/uart.txt 2>/dev/null | tr -d "\r" | tail -80
echo LOGTAIL; tail -30 {base}/run-hyp8.log 2>/dev/null
echo COUNTS; wc -c {base}/uart.txt {base}/run-hyp8.log 2>/dev/null
'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
