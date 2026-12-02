import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import collections,stat
p=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio')
b=p.read_bytes();pos=0;entries=[];kinds=collections.Counter();sizes=collections.Counter();names=[]
while pos+110<=len(b):
 h=b[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vals=[int(h[6+i*8:14+i*8],16) for i in range(13)]
 mode=vals[1];body=vals[6];namelen=vals[11];pos0=pos+110
 name=b[pos0:pos0+namelen-1].decode(errors='replace')
 pos=(pos0+namelen+3)&~3
 pos=(pos+body+3)&~3
 if name=='TRAILER!!!':break
 entries.append((name,mode,body));kind=stat.S_IFMT(mode);kinds[kind]+=1;sizes[kind]+=body
 if len(names)<20:names.append(name)
print('entries',len(entries),'kinds',kinds,'sizes',sizes,'bytes',len(b),'first',names)
print('largest')
for x in sorted(entries,key=lambda x:x[2],reverse=True)[:15]:print(x[2],oct(x[1]),x[0])
print('regular',sum(1 for x in entries if stat.S_ISREG(x[1])),'dirs',sum(1 for x in entries if stat.S_ISDIR(x[1])),'links',sum(1 for x in entries if stat.S_ISLNK(x[1])))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
