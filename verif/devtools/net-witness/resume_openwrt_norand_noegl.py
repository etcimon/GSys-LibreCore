import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''set -e
cd /opt/testharness/cache/openwrt-norand
sed -i 's/^CONFIG_PACKAGE_g6lc-egl-probe=y/# CONFIG_PACKAGE_g6lc-egl-probe is not set/' .config
make defconfig >/tmp/openwrt-defconfig-resume.log 2>&1
grep -E 'CONFIG_PACKAGE_g6lc-egl-probe|CONFIG_SLAB_FREELIST_RANDOM' .config || true
cat > /opt/testharness/build-openwrt-norand-resume.sh <<'EOS'
#!/bin/bash
cd /opt/testharness/cache/openwrt-norand
exec make -j4 V=s
EOS
chmod +x /opt/testharness/build-openwrt-norand-resume.sh
nohup /opt/testharness/build-openwrt-norand-resume.sh >>/opt/testharness/build-logs/openwrt-norand.log 2>&1 </dev/null & echo $! > /opt/testharness/build-logs/openwrt-norand.pid
cat /opt/testharness/build-logs/openwrt-norand.pid
'''
p=r.run(cmd,check=False,capture=True,timeout=60)
print(p.stdout[-1000:]);print(p.stderr[-500:])
r.close()
