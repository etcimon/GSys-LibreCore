import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=open('.devin-tmp/build-openwrt-fastmem64.sh','rb').read()
enc=base64.b64encode(script).decode()
r=th.Remote(th.HOST);r.start_master()
p=r.run('echo '+enc+' | base64 -d > /opt/testharness/build-openwrt-fastmem64.sh && chmod +x /opt/testharness/build-openwrt-fastmem64.sh && echo installed',check=False,capture=True,timeout=20)
print(p.stdout,p.stderr[-300:])
p2=r.run('rm -f /opt/testharness/build-logs/openwrt-fastmem64.log; nohup bash /opt/testharness/build-openwrt-fastmem64.sh > /opt/testharness/build-logs/openwrt-fastmem64.log 2>&1 </dev/null & echo $!',check=False,capture=True,timeout=15)
print('buildpid',p2.stdout.strip())
r.close()
