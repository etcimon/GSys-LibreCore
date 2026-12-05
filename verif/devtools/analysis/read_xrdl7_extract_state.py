import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import struct,time
pid=1569250
# xrdl7 backing: anonymous region base plus 0xb470 object-header offset; validated by initrd magic at DRAM+32MiB.
mem=0x7b1aecb87000+0xb470
KIMG=0xffffffff80000000
KLOAD_BIAS=0x200000
DIRECT=0xffffffd780000000
syms={
'initrd_end':0xffffffff814dc050,'initrd_start':0xffffffff814dc058,
'wfile_pos':0xffffffff80a009b8,'wfile':0xffffffff80a009c0,'collect':0xffffffff80a009e0,
'remains':0xffffffff80a009e8,'collected':0xffffffff80a009f0,'next_header':0xffffffff80a009f8,
'this_header':0xffffffff80a00a00,'byte_count':0xffffffff80a00a08,'victim':0xffffffff80a00a10,
'next_state':0xffffffff80a00a18,'state':0xffffffff80a00a1c,'name_len':0xffffffff80a00a30,
'body_len':0xffffffff80a00a38,'mode':0xffffffff80a00a40,
}
def kern_phys(v):return (v&0xffffffff)+KLOAD_BIAS
def read_phys(pa,n):
 off=pa-0x80000000
 if not (0<=off<256*1024*1024):raise ValueError(('pa',hex(pa),hex(off)))
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(mem+off);return f.read(n)
def read_ksym(v,n):return read_phys(kern_phys(v),n)
def u64sym(v):return struct.unpack('<Q',read_ksym(v,8))[0]
def u32sym(v):return struct.unpack('<I',read_ksym(v,4))[0]
def read_kptr(p,n):
 if not (DIRECT+0x80000000 <= p < DIRECT+0x90000000):raise ValueError(('ptr',hex(p)))
 return read_phys(p-DIRECT,n)
vals={k:u64sym(v) for k,v in syms.items() if k not in ('state','next_state','name_len','body_len','mode')}
vals.update({k:u32sym(v) for k,v in syms.items() if k in ('state','next_state','name_len','body_len','mode')})
start=vals['initrd_start'];end=vals['initrd_end'];total=end-start
pos=vals['victim']-start if start and DIRECT+0x80000000<=vals['victim']<DIRECT+0x90000000 else -1
states=['Start','Collect','GotHeader','SkipIt','GotName','CopyFile','GotSymlink','Reset']
print('time',time.strftime('%H:%M:%S'),'total',hex(total),total,'pos',hex(pos),pos,'pct',round(pos*100/total,2) if total else -1)
print('state',vals['state'],states[vals['state']] if vals['state']<len(states) else '?','next',vals['next_state'],'this_header',hex(vals['this_header']),'next_header',hex(vals['next_header']),'byte_count',hex(vals['byte_count']))
print('body_len',hex(vals['body_len']),'name_len',hex(vals['name_len']),'mode',oct(vals['mode']),'wfile',hex(vals['wfile']),'wfile_pos',hex(vals['wfile_pos']))
print('victim',hex(vals['victim']),'collected',hex(vals['collected']),'collect',hex(vals['collect']),'remains',hex(vals['remains']))
for ptrname in ('collected','victim'):
 p=vals[ptrname]
 try:
  b=read_kptr(p,120)
  print(ptrname+'_bytes',repr(b))
 except Exception as e: print(ptrname+'_bytes','ERR',e)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
