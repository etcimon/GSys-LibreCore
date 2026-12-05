import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag='hyp8-bootwitness-squashfix3-1cpu'
r=th.Remote(th.HOST); r.start_master()
try:
 cmd=f"echo FILES; ls -lh /opt/testharness/runs/{tag}/output/* 2>/dev/null | head; echo UARTLOG; grep -aE 'OpenSBI|Linux|panic|Oops|uart|UART|printc|Runtime SBI|BootHart' /opt/testharness/runs/{tag}/output/run-hyp8.log 2>/dev/null | tail -30; echo ENDTEST; grep -aE 'end_of_test|SUCCESS|FAIL|assert|fatal|Error' /opt/testharness/runs/{tag}/output/run-hyp8.log 2>/dev/null | tail -20; echo PC; tail -8 /opt/testharness/runs/{tag}/output/run-hyp8.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally:r.close()
