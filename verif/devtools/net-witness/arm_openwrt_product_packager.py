import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''
set -e
cat > /opt/testharness/package-openwrt-product-when-ready.sh <<'EOS'
#!/bin/bash
set -euxo pipefail
SRC=/opt/testharness/cache/openwrt-norand
BPID=$(cat /opt/testharness/build-logs/openwrt-norand.pid)
OUTIMG=/opt/testharness/smt2pkg/Image-openwrt-norand-product
PKG=""
for i in $(seq 1 720); do
  PKG=$(ls -1 "$SRC"/bin/targets/sifiveu/generic/*initramfs-kernel.bin 2>/dev/null | head -1 || true)
  if [ -n "$PKG" ]; then
    S1=$(stat -c%s "$PKG" 2>/dev/null || echo 0); sleep 10; S2=$(stat -c%s "$PKG" 2>/dev/null || echo 1)
    [ "$S1" = "$S2" ] && [ "$S1" -gt 1000000 ] && break
  fi
  kill -0 "$BPID" 2>/dev/null || break
  sleep 30
done
[ -n "$PKG" ] || { echo NO_OPENWRT_INITRAMFS_PRODUCT; exit 1; }
gzip -dc "$PKG" > "$OUTIMG"
cd /opt/testharness/smt2pkg
export G6LC_SMT2=/opt/testharness/smt2pkg/software/smt2-linux
export SMT2_LINUX_OUT=/opt/testharness/smt2pkg/out-openwrt-norand
export OPENSBI_SRC=/opt/testharness/smt2pkg/out/opensbi
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
export LINUX_IMAGE="$OUTIMG"
mkdir -p "$SMT2_LINUX_OUT"
bash software/smt2-linux/scripts/build-opensbi-smt2.sh --skip-fetch
mkdir -p /opt/testharness/runs/fw1cpu-openwrt-norand/output
cp "$SMT2_LINUX_OUT/fw_payload.elf" /opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf
sha256sum /opt/testharness/runs/fw1cpu-openwrt-norand/output/fw_payload.elf | tee /opt/testharness/runs/fw1cpu-openwrt-norand/output/firmware.sha256
echo PACKAGE_DONE
EOS
chmod +x /opt/testharness/package-openwrt-product-when-ready.sh
nohup /opt/testharness/package-openwrt-product-when-ready.sh >/opt/testharness/build-logs/package-openwrt-product.log 2>&1 </dev/null & echo $! > /opt/testharness/build-logs/package-openwrt-product.pid
cat /opt/testharness/build-logs/package-openwrt-product.pid
'''
p=r.run(cmd,check=False,capture=True,timeout=20)
print('OUT',p.stdout);print('ERR',p.stderr[-300:])
r.close()
