import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("tail -c 1800 /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/uart.txt; echo; echo PC8020; /opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm -n /opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf 2>/dev/null | awk '$1<=\"0000000080201102\"' | tail -8; echo ERR; grep -E '%Error|Oops|panic|Assertion' /opt/testharness/runs/hyp8-bootwitness-iqkill-fasttime/output/run-hyp8.log | tail -10",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
