import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r'''set -e
echo FWFILES; find /opt/testharness/runs/fw1cpu-stage -maxdepth 4 -type f | sed -n '1,80p'
echo KERNELCFG; find /opt/testharness -maxdepth 5 \( -name .config -o -name 'config-*' -o -name '*.config' \) 2>/dev/null | grep -Ei 'linux|openwrt|kernel|fw1' | head -40
echo GREP; grep -Rah '^CONFIG_HZ\|^# CONFIG_HZ\|CONFIG_RANDOM' /opt/testharness/runs/fw1cpu-stage 2>/dev/null | head -80 || true
'''
p=r.run(cmd,check=False,capture=True,timeout=35)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
