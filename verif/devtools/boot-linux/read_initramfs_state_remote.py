import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import struct
pid=1569250
base=0x7b1aecb87000+0xb470
# inferred backing offset: external archive starts at region+0x200b470 for DRAM+0x2000000
syms={
'wfile_pos':0xffffffff80a009b8,'wfile':0xffffffff80a009c0,'name_buf':0xffffffff80a009c8,
'symlink_buf':0xffffffff80a009d0,'header_buf':0xffffffff80a009d8,'collect':0xffffffff80a009e0,
'remains':0xffffffff80a009e8,'collected':0xffffffff80a009f0,'next_header':0xffffffff80a009f8,
'this_header':0xffffffff80a00a00,'byte_count':0xffffffff80a00a08,'victim':0xffffffff80a00a10,
'next_state':0xffffffff80a00a18,'state':0xffffffff80a00a1c,'hdr_csum':0xffffffff80a00a20,
'rdev':0xffffffff80a00a24,'gid':0xffffffff80a00a28,'uid':0xffffffff80a00a2c,'name_len':0xffffffff80a00a30,
'body_len':0xffffffff80a00a38,'mode':0xffffffff80a00a40,'nlink':0xffffffff80a00a48,
'minor':0xffffffff80a00a50,'major':0xffffffff80a00a58,'ino':0xffffffff80a00a60,
'message':0xffffffff80a00b68,'io_csum':0xffffffff80a00b70,'csum_present':0xffffffff80a00b74,
'initrd_start':0xffffffff814dc050,'initrd_end':0xffffffff814dc058,
}
# most scalar fields are 8-byte unsigned long/loff_t/pointers; enum/u32 fields use low 4 bytes
def read(addr,n):
 off=(addr & 0xffffffff)+0x200000-0x80000000
 with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
  f.seek(base+off);return f.read(n)
def u64(addr):return struct.unpack('<Q',read(addr,8))[0]
def u32(addr):return struct.unpack('<I',read(addr,4))[0]
for name in ['initrd_start','initrd_end','this_header','next_header','byte_count','victim','collected','collect','remains','body_len','name_len','wfile','wfile_pos','message']:
 print(name,hex(u64(syms[name])))
for name in ['next_state','state','hdr_csum','rdev','gid','uid','mode','nlink','minor','major','csum_present']:
 print(name,hex(u32(syms[name])))
# name_buf is a pointer to static or allocated buffer? print bytes at collected kernel virtual address if plausible
for ptrname in ['collected','victim','name_buf','header_buf','symlink_buf']:
 p=u64(syms[ptrname])
 print(ptrname,'ptr',hex(p))
 if 0xffffffff80000000 <= p < 0xffffffff84000000:
  off=(p&0xffffffff)+0x200000-0x80000000
  with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
   f.seek(base+off); b=f.read(160)
  print(ptrname+'_bytes',repr(b[:120]))
# validate external initrd start
with open(f'/proc/{pid}/mem','rb',buffering=0) as f:
 f.seek(base+0x2000000);print('ext_start',repr(f.read(32)))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|sudo -n python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
