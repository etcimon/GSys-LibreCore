import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import struct,time,re
from pathlib import Path
pid=1569250
mem=0x7b1aecb87000+0xb470
KLOAD_BIAS=0x200000
DIRECT=0xffffffd780000000
syms={
'initrd_end':0xffffffff814dc050,'initrd_start':0xffffffff814dc058,
'wfile_pos':0xffffffff80a009c0-8,'wfile':0xffffffff80a009c0,
'remains':0xffffffff80a009e8,'collected':0xffffffff80a009f0,'next_header':0xffffffff80a009f8,
'this_header':0xffffffff80a00a00,'byte_count':0xffffffff80a00a08,'victim':0xffffffff80a00a10,
'next_state':0xffffffff80a00a18,'state':0xffffffff80a00a1c,'name_len':0xffffffff80a00a30,
'body_len':0xffffffff80a00a38,'mode':0xffffffff80a00a40,
}
# correct wfile_pos explicitly; the expression above is intentionally overwritten below for readability
syms['wfile_pos']=0xffffffff80a009b8
def kern_phys(v):return (v&0xffffffff)+KLOAD_BIAS
def read_phys(pa,n):
 off=pa-0x80000000
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(mem+off);return f.read(n)
def read_ksym(v,n):return read_phys(kern_phys(v),n)
def u64sym(v):return struct.unpack('<Q',read_ksym(v,8))[0]
def u32sym(v):return struct.unpack('<I',read_ksym(v,4))[0]
def read_kptr(p,n):
 if not (DIRECT+0x80000000 <= p < DIRECT+0x90000000):raise ValueError(hex(p))
 return read_phys(p-DIRECT,n)
vals={k:u64sym(v) for k,v in syms.items() if k not in ('state','next_state','name_len','body_len','mode')}
vals.update({k:u32sym(v) for k,v in syms.items() if k in ('state','next_state','name_len','body_len','mode')})
# archive order lookup
b=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio').read_bytes()
pos=0;entries=[];byname={}
while pos+110<=len(b):
 h=b[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vv=[int(h[6+i*8:14+i*8],16) for i in range(13)]
 body=vv[6];nl=vv[11];hdr=pos;ns=pos+110
 name=b[ns:ns+nl-1].decode(errors='replace')
 end=(ns+nl+3)&~3;end=(end+body+3)&~3
 entries.append((hdr,end,name,body));byname[name]=(len(entries)-1,hdr,end,body)
 pos=end
 if name=='TRAILER!!!':break
name=''
try:
 raw=read_kptr(vals['collected'],160)
 name=raw.split(b'\0',1)[0].decode(errors='replace')
except Exception as e: name='?'+str(e)
start=vals['initrd_start'];end=vals['initrd_end'];total=end-start
vpos=vals['victim']-start if start else -1
states=['Start','Collect','GotHeader','SkipIt','GotName','CopyFile','GotSymlink','Reset']
ent=byname.get(name)
log=Path('/opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitxrdl7-800/output/run-hyp8.log').read_text(errors='replace')
ms=re.findall(r'\[cycprog\].*?cyc=(\d+).*?retired=(\d+)',log)
cyc,ret=map(int,ms[-1]) if ms else (0,0)
print('time',time.strftime('%H:%M:%S'),'cyc',cyc,'retired',ret)
print('pos',hex(vpos),vpos,'pct',round(vpos*100/total,2),'state',states[vals['state']] if vals['state']<len(states) else vals['state'],'this_header',hex(vals['this_header']))
print('entry_name',repr(name),'entry',ent[0] if ent else '?','of',len(entries),'hdr',hex(ent[1]) if ent else '?','end',hex(ent[2]) if ent else '?','body',ent[3] if ent else '?')
print('body_len',vals['body_len'],'name_len',vals['name_len'],'wfile_pos',hex(vals['wfile_pos']),'byte_count',hex(vals['byte_count']))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
