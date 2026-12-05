import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote='''
import subprocess,re
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/vmlinux'
out=subprocess.run(['nm',base],capture_output=True,text=True).stdout
keys=['tty','pty','vt','con','serial','usb','xhci','virtio','pci','net','inet','bridge','vlan','spi','i2c','mmc','block','mtd','input','sound','drm','fb','clk','gpio','power','hwmon','watchdog','scsi','ata','phy','led','crypto']
rows=[]
for line in out.splitlines():
 p=line.split()
 if len(p)>=3 and p[2].startswith('__initcall_') and any(k in p[2].lower() for k in keys): rows.append(p[2])
print('count',len(rows))
for n in rows: print(n)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
