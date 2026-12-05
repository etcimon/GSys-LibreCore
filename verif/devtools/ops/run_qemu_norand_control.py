import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''set -e
OUT=/opt/testharness/runs/qemu-openwrt-norand-control
mkdir -p "$OUT"
rm -f "$OUT/serial.log" "$OUT/qemu.log"
timeout 90 /opt/testharness/g6lc-qemu/build/qemu/qemu-system-riscv64 \
  -machine virt -cpu rv64 -smp 1 -m 512 \
  -bios default \
  -kernel /opt/testharness/smt2pkg/Image-openwrt-norand-product \
  -append 'console=ttyS0,115200 rdinit=/init loglevel=7' \
  -display none -monitor none -no-reboot \
  -serial file:$OUT/serial.log >$OUT/qemu.log 2>&1 || true
echo markers
grep -aE 'Linux version|Unpacking initramfs|random: crng init done|Run /init|procd: - init -|Please press Enter|Kernel panic|Oops' "$OUT/serial.log" | tail -30 || true
echo tail
tail -20 "$OUT/serial.log" | tr -d '\000' || true
'''
p=r.run(cmd,check=False,capture=True,timeout=110)
print(p.stdout[-5000:]);print('ERR',p.stderr[-500:])
r.close()
