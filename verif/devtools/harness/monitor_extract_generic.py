import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
pid=sys.argv[1];tag=sys.argv[2];cpio=sys.argv[3]
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import struct,time,re,sys
from pathlib import Path
pid=int(sys.argv[1]);tag=sys.argv[2];cpio=sys.argv[3]
KLOAD_BIAS=0x200000
DIRECT=0xffffffd780000000
syms={
'initrd_end':0xffffffff814dc050,'initrd_start':0xffffffff814dc058,
'wfile_pos':0xffffffff80a009b8,'wfile':0xffffffff80a009c0,
'remains':0xffffffff80a009e8,'collected':0xffffffff80a009f0,'next_header':0xffffffff80a009f8,
'this_header':0xffffffff80a00a00,'byte_count':0xffffffff80a00a08,'victim':0xffffffff80a00a10,
'next_state':0xffffffff80a00a18,'state':0xffffffff80a00a1c,'name_len':0xffffffff80a00a30,
'body_len':0xffffffff80a00a38,'mode':0xffffffff80a00a40,
}
rawarchive=Path(cpio).read_bytes();needle=rawarchive[:96]
# Locate the external/initramfs archive bytes in the largest heap region, then derive the DRAM backing base.
maps=[]
for l in open(f'/proc/{pid}/maps'):
 p=l.split()
 if len(p)<2 or 'rw' not in p[1]:continue
 a,b=[int(x,16) for x in p[0].split('-')]
 maps.append((b-a,a,b,p[-1] if len(p)>=6 else ''))
large=[x for x in maps if x[0]>=32*1024*1024]
if not large:raise SystemExit('no large rw mapping')
found=None;baseheap=None
with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
 for sz,a,b,name in sorted(large,reverse=True):
  pos=a;overlap=b''
  while pos<b and found is None:
   chunk=min(8*1024*1024,b-pos)
   f.seek(pos);data=overlap+f.read(chunk)
   i=data.find(needle)
   if i>=0:
    found=pos+i-len(overlap);baseheap=(a,b);break
   overlap=data[-95:]
   pos+=chunk
  if found is not None:break
 if found is None:raise SystemExit('archive needle not found')
 membase=found-(0x82000000-0x80000000)
 def read_phys(pa,n):
  off=pa-0x80000000
  with open(f'/proc/{pid}/mem','rb',buffering=0) as rf:
   rf.seek(membase+off);return rf.read(n)
 def kern_phys(v):return (v&0xffffffff)+KLOAD_BIAS
 def read_ksym(v,n):return read_phys(kern_phys(v),n)
 def u64sym(v):return struct.unpack('<Q',read_ksym(v,8))[0]
 def u32sym(v):return struct.unpack('<I',read_ksym(v,4))[0]
 def read_kptr(p,n):
  if not (DIRECT+0x80000000 <= p < DIRECT+0x90000000):raise ValueError(hex(p))
  return read_phys(p-DIRECT,n)
 vals={k:u64sym(v) for k,v in syms.items() if k not in ('state','next_state','name_len','body_len','mode')}
 vals.update({k:u32sym(v) for k,v in syms.items() if k in ('state','next_state','name_len','body_len','mode')})
# archive order lookup, tolerant of align8 extra NUL name padding
pos=0;entries=[];byname={}
while pos+110<=len(rawarchive):
 h=rawarchive[pos:pos+110]
 if h[:6] not in (b'070701',b'070702'):break
 vv=[int(h[6+i*8:14+i*8],16) for i in range(13)]
 body=vv[6];nl=vv[11];hdr=pos;ns=pos+110
 name=rawarchive[ns:ns+nl].split(b'\0',1)[0].decode(errors='replace')
 end=(ns+nl+3)&~3;end=(end+body+3)&~3
 entries.append((hdr,end,name,body));byname[name]=(len(entries)-1,hdr,end,body)
 pos=end
 if name=='TRAILER!!!':break
name=''
try:
 raw=read_kptr(vals['collected'],160)
 name=raw.split(b'\0',1)[0].decode(errors='replace')
except Exception as e:name='?'+str(e)
start=vals['initrd_start'];end=vals['initrd_end'];total=end-start
vpos=vals['victim']-start if start else -1
states=['Start','Collect','GotHeader','SkipIt','GotName','CopyFile','GotSymlink','Reset']
ent=byname.get(name)
log=Path('/opt/testharness/runs')/tag/'output/run-hyp8.log'
ms=re.findall(r'\[cycprog\].*?cyc=(\d+).*?retired=(\d+)',log.read_text(errors='replace')) if log.exists() else []
cyc,ret=map(int,ms[-1]) if ms else (0,0)
print('time',time.strftime('%H:%M:%S'),'pid',pid,'cyc',cyc,'retired',ret)
print('memfound',hex(found),'membase',hex(membase),'heap',hex(baseheap[0]),hex(baseheap[1]))
print('initrd',hex(start),hex(end),'pos',hex(vpos),vpos,'pct',round(vpos*100/total,2) if total else '?','state',states[vals['state']] if vals['state']<len(states) else vals['state'],'this_header',hex(vals['this_header']))
print('entry_name',repr(name),'entry',ent[0] if ent else '?','of',len(entries),'hdr',hex(ent[1]) if ent else '?','end',hex(ent[2]) if ent else '?','body',ent[3] if ent else '?')
print('body_len',vals['body_len'],'name_len',vals['name_len'],'wfile_pos',hex(vals['wfile_pos']),'byte_count',hex(vals['byte_count']))
'''
enc=base64.b64encode(remote.encode()).decode();cmd='echo '+enc+'|base64 -d|sudo -n python3 - '+pid+' '+tag+' '+cpio+' 2>&1';p=r.run(cmd,capture=True,check=False,timeout=40);print(p.stdout);r.close()
