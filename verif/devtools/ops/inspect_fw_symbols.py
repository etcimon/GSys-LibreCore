import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="OBJ=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-readelf; $OBJ -h /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf | head -40; echo SYM; $OBJ -sW /opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf 2>/dev/null | grep -E '8065f|kernel|payload|_start' | head -40"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout[-5000:])
finally:r.close()
