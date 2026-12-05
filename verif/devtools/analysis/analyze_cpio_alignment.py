import sys,base64,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import stat,collections
b=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
pos=0;rows=[]
while pos+110<=len(b):
 h=b[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vals=[int(h[6+i*8:14+i*8],16) for i in range(13)]
 body=vals[6];nl=vals[11];hdr=pos;ns=pos+110
 name=b[ns:ns+nl-1].decode(errors='replace')
 data=(ns+nl+3)&~3
 end=(data+body+3)&~3
 if stat.S_ISREG(vals[1]) and body:rows.append((name,body,hdr%8,data%8,end%8,hdr,data))
 pos=end
 if name=='TRAILER!!!':break
cnt=collections.Counter((r[3],r[4]) for r in rows)
bytes_=collections.Counter()
for r in rows:bytes_[(r[3],r[4])]+=r[1]
print('regular entries',len(rows),'body bytes',sum(r[1] for r in rows))
print('(data_mod8,end_mod8) entries',cnt)
print('(data_mod8,end_mod8) bytes',bytes_)
print('data_mod8 bytes',collections.Counter({m:sum(r[1] for r in rows if r[3]==m) for m in range(8)}))
print('largest')
for r in sorted(rows,key=lambda x:x[1],reverse=True)[:20]:print(r[1],r[3],r[4],r[0],hex(r[5]),hex(r[6]))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
