import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import subprocess,bisect,struct
base='/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93'
vml=base+'/vmlinux';tc='/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-'
out=subprocess.run([tc+'nm','-n',vml],capture_output=True,text=True).stdout
syms={};ordered=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:a=int(p[0],16);syms[p[2]]=a;ordered.append((a,p[2]))
  except:pass
ordered.sort();addrs=[x[0] for x in ordered]
def sym(a):
 i=bisect.bisect_right(addrs,a)-1
 return ordered[i][1] if i>=0 else '?'
starts=[];ends=[]
for level in range(8):
 for suffix in ['',str(level)]:
  pass
for level in range(8):
 s=syms.get('__initcall%d_start'%level);e=syms.get('__initcall%d_end'%(level+1)) if level<7 else syms.get('__initcall_end')
 if s and e:starts.append((level,s,e))
# consolidated section: file offset = vaddr - init_data_vaddr + init_data_off
secv=0xffffffff80a00000;seco=0x830000
b=open(vml,'rb').read()
print('levels',starts)
total=0
for level,s,e in starts:
 ents=[]
 for a in range(s,e,8):
  off=seco+(a-secv);fp=struct.unpack_from('<Q',b,off)[0];ents.append((fp,sym(fp)))
 total+=len(ents)
 print('LEVEL',level,'count',len(ents),'first',[(hex(x),n) for x,n in ents[:4]],'last',[(hex(x),n) for x,n in ents[-4:]])
 if level in [0,1,2,3,4,5,6,7]:
  names=' '.join(n for x,n in ents)
  for key in ['netlink_proto_init','chr_dev_init','pty_init','con_init','serio_init','input_init','pps_init','ptp_init','edac_init','inet_init','populate_rootfs']:
   if key in names:
    idx=[n for x,n in ents].index(key);print(' POS',key,level,idx,hex(ents[idx][0]))
print('total',total)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=25);print(p.stdout);r.close()
