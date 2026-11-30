import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
    cmd = r'''
echo STATUS; cat /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/sfencefix-status.txt 2>/dev/null | head -8
echo MAIN_CYC; grep cycprog /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log 2>/dev/null | tail -2
echo LONG_CYC; grep cycprog /opt/testharness/runs/hyp8-bootwitness-sfencefix-long1/output/run-hyp8.log 2>/dev/null | tail -2
echo PS; ps -eo pid,etime,pcpu,cmd | grep Variane_testharness | grep bootwitness-sfencefix | grep -v grep | sed 's/ +.*fw_payload.elf/ .../'
echo UART; tail -c 2200 /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/uart.txt 2>/dev/null
'''
    p=r.run(cmd,check=False,capture=True,timeout=30)
    print(p.stdout[-6000:])
finally:
    r.close()
