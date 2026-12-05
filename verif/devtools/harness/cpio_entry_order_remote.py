import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import stat,bisect
p=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio')
b=p.read_bytes();pos=0;entries=[]
while pos+110<=len(b):
 h=b[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vals=[int(h[6+i*8:14+i*8],16) for i in range(13)]
 mode=vals[1];body=vals[6];namelen=vals[11];hdrpos=pos;pos0=pos+110
 name=b[pos0:pos0+namelen-1].decode(errors='replace')
 end=(pos0+namelen+3)&~3;end=(end+body+3)&~3
 entries.append((hdrpos,end,name,mode,body))
 pos=end
 if name=='TRAILER!!!':break
print('total_entries_including_trailer',len(entries),'bytes',len(b))
for target in ['etc/uci-defaults/50-dnsmasq-migrate-ipset.sh','bin/busybox','etc/inittab','sbin/procd','lib/libc.so','www/index.html','TRAILER!!!']:
 for i,e in enumerate(entries):
  if e[2]==target:
   print('target',target,'idx',i,'of',len(entries),'hdr',hex(e[0]),'end',hex(e[1]),'body',e[4]);break
 else: print('target',target,'missing')
print('around current')
cur=next((i for i,e in enumerate(entries) if e[2]=='etc/uci-defaults/50-dnsmasq-migrate-ipset.sh'),0)
for i in range(max(0,cur-4),min(len(entries),cur+10)):
 e=entries[i];print(i,hex(e[0]),hex(e[1]),e[2],e[4])
# distribution after current
rest=entries[cur:]
print('after_cur_entries',len(rest),'bytes_to_end',len(b)-entries[cur][0],'regular_bodies_after',sum(e[4] for e in rest if stat.S_ISREG(e[3])))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
