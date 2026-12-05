import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
set -e
cat > /opt/testharness/package-openwrt-norand-when-ready.sh <<'EOS'
#!/bin/bash
set -euxo pipefail
SRC=/opt/testharness/cache/openwrt-norand
BPID=$(cat /opt/testharness/build-logs/openwrt-norand.pid)
IMG=""
while kill -0 "$BPID" 2>/dev/null; do
  IMG=$(find "$SRC/build_dir" -path '*linux-sifiveu_generic/Image-initramfs' -type f 2>/dev/null | head -1 || true)
  if [ -n "$IMG" ]; then S1=$(stat -c%s "$IMG" 2>/dev/null || echo 0); sleep 10; S2=$(stat -c%s "$IMG" 2>/dev/null || echo 1); [ "$S1" = "$S2" ] && [ "$S1" -gt 1000000 ] && break; fi
  sleep 50
done
IMG=$(find "$SRC/build_dir" -path '*linux-sifiveu_generic/Image-initramfs' -type f 2>/dev/null | head -1 || true)
if [ -z "$IMG" ]; then IMG=$(find "$SRC/build_dir" -path '*linux-sifiveu_generic/Image' -type f 2>/dev/null | head -1 || true); fi
if [ -z "$IMG" ]; then echo NO_IMAGE; exit 1; fi
cp "$IMG" /opt/testharness/smt2pkg/Image-openwrt-norand
cd /opt/testharness/smt2pkg
export G6LC_SMT2=/opt/testharness/smt2pkg/software/smt2-linux
export SMT2_LINUX_OUT=/opt/testharness/smt2pkg/out-openwrt-norand
export OPENSBI_SRC=/opt/testharness/smt2pkg/out/opensbi
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE=/opt/testharness/smt2pkg/Image-openwrt-norand
mkdir -p "$SMT2_LINUX_OUT"
cp -a /opt/testharness/smt2pkg/out/opensbi "$SMT2_LINUX_OUT/opensbi" 2>/dev/null || true
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
mkdir -p /opt/testharness/runs/fw1cpu-openwrt-norand/output
cp "$SMT2_LINUX_OUT/fw_payload.elf" /opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf
sha256sum /opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf | tee /opt/testharness/runs/fw1cpu-openwrt-norand/output/firmware.sha256
echo PACKAGE_DONE
EOS
chmod +x /opt/testharness/package-openwrt-norand-when-ready.sh
nohup /opt/testharness/package-openwrt-norand-when-ready.sh >/opt/testharness/build-logs/package-openwrt-norand.log 2>&1 </dev/null & echo $! > /opt/testharness/build-logs/package-openwrt-norand.pid
cat /opt/testharness/build-logs/package-openwrt-norand.pid
'''
p=r.run(cmd,check=False,capture=True,timeout=20)
print('OUT',p.stdout);print('ERR',p.stderr[-300:])
r.close()
