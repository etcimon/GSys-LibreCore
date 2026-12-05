import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
r.push_tree(Path('.'),Path('.devin-tmp/openwrt-scripts-files.txt'),'/opt/testharness/openwrt-g6lc-scripts')
cmd=r'''
set -e
mkdir -p /opt/testharness/build-logs
cat > /opt/testharness/build-openwrt-norand.sh <<'EOS'
#!/bin/bash
set -euxo pipefail
SRC=/opt/testharness/cache/openwrt-norand
if [ ! -f "$SRC/Makefile" ]; then git clone --depth 1 --branch v24.10.2 https://github.com/openwrt/openwrt.git "$SRC"; fi
export OPENWRT_SRC="$SRC"
bash /opt/testharness/openwrt-g6lc-scripts/g6lc_qemu/openwrt/apply-patches.sh
printf '\n# CONFIG_SLAB_FREELIST_RANDOM is not set\n' >> "$SRC/target/linux/sifiveu/config-6.6"
cd "$SRC"
if [ -f feeds.conf ]; then ./scripts/feeds update -a; ./scripts/feeds install -a -p packages || true; fi
make defconfig
make -j4 V=s
EOS
chmod +x /opt/testharness/build-openwrt-norand.sh
nohup /opt/testharness/build-openwrt-norand.sh >/opt/testharness/build-logs/openwrt-norand.log 2>&1 </dev/null & echo $! > /opt/testharness/build-logs/openwrt-norand.pid
cat /opt/testharness/build-logs/openwrt-norand.pid
'''
p=r.run(cmd,check=False,capture=True,timeout=30)
print('OUT',p.stdout);print('ERR',p.stderr[-500:])
r.close()
