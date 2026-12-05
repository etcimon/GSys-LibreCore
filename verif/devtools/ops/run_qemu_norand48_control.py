import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''OUT=/opt/testharness/runs/qemu-openwrt-norand48-control
mkdir -p "$OUT"; rm -f "$OUT/serial.log" "$OUT/qemu.log"
timeout 35 /opt/testharness/g6lc-qemu/build/qemu/qemu-system-riscv64 \
  -machine virt -cpu rv64 -smp 1 -m 48 \
  -bios default -kernel /opt/testharness/smt2pkg/Image-openwrt-norand-product \
  -append 'console=ttyS0,115200 rdinit=/init loglevel=7' \
  -display none -monitor none -no-reboot -serial file:$OUT/serial.log >$OUT/qemu.log 2>&1 || true
echo markers
grep -aE 'Memory:|Out of memory|Kernel panic|Run /init|procd: - init -|Please press Enter' "$OUT/serial.log" | tail -20 || true
'''
p=r.run(cmd,check=False,capture=True,timeout=50);print(p.stdout[-4000:]);r.close()
