import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
import stat,hashlib,subprocess,tempfile,os
src=Path('/opt/testharness/cache/openwrt-norand/build_dir/target-riscv64_riscv64_musl/linux-sifiveu_generic/linux-6.6.93/usr/initramfs_data.cpio')
dst=Path('/opt/testharness/smt2pkg/initramfs_data.align8.cpio')
b=src.read_bytes()

def parse(buf):
 pos=0;out=[]
 while pos+110<=len(buf):
  h=buf[pos:pos+110]
  if h[:6]!=b'070701':break
  vals=[int(h[6+i*8:14+i*8],16) for i in range(13)]
  body=vals[6];nl=vals[11];ns=pos+110
  namebytes=buf[ns:ns+nl]
  nameend=(ns+nl+3)&~3
  datastart=nameend
  dataend=datastart+body
  nextpos=(dataend+3)&~3
  out.append(dict(pos=pos,h=h,vals=vals,body=body,nl=nl,ns=ns,namebytes=namebytes,name=namebytes.split(b'\0',1)[0],nameend=nameend,datastart=datastart,dataend=dataend,nextpos=nextpos,data=buf[datastart:dataend]))
  pos=nextpos
  if out[-1]['name']==b'TRAILER!!!':break
 return out

ents=parse(b)
if len(ents)!=837 or len(b)!=7303680:raise SystemExit(f'unexpected input entries={len(ents)} len={len(b)}')
res=bytearray();changed=0;large_changed=0;bad=[]
for e in ents:
 pos=len(res)
 assert pos%4==0
 vals=e['vals'][:];nl=e['nl'];add=0
 mode=vals[1];body=vals[6]
 def nalign(n):return (((n)+1)&~3)+2
 bodystart=pos+110+nalign(nl)
 # N_ALIGN is total name bytes after the 110-byte header, so this is exact body start.
 if stat.S_ISREG(mode) and body>0 and bodystart%8==4:
  add=4;bodystart+=4
 if stat.S_ISREG(mode) and body>0 and bodystart%8!=0:
  bad.append((e['name'],bodystart%8))
 vals[11]=nl+add
 magic=e['h'][:6]
 hdr=magic+b''.join((f'{x & 0xffffffff:08X}'.encode()) for x in vals)
 if len(hdr)!=110:raise SystemExit('header length error')
 res+=hdr
 res+=e['namebytes']+b'\0'*add
 # pad name/header area to 4 bytes exactly as the format requires
 while len(res)%4:res.append(0)
 if len(res)!=bodystart:raise SystemExit(f'body start mismatch {e["name"]}: got {len(res):x} want {bodystart:x}')
 res+=e['data']
 while len(res)%4:res.append(0)
 if add:
  changed+=1
  if body>=4096:large_changed+=1
# pad archive to 512-byte block like gen_init_cpio output
while len(res)%512:res.append(0)
out=bytes(res)
# Parse output and compare logical entries, modes, and data.
oe=parse(out)
if len(oe)!=len(ents):raise SystemExit(f'entry count mismatch {len(oe)} != {len(ents)}')
for i,(a,c) in enumerate(zip(ents,oe)):
 if a['name']!=c['name'] or a['vals'][1]!=c['vals'][1] or a['data']!=c['data']:
  raise SystemExit(f'logical mismatch at {i} {a["name"]}')
reg=[x for x in oe if stat.S_ISREG(x['vals'][1]) and x['body']>0]
mods={m:sum(x['body'] for x in reg if x['datastart']%8==m) for m in range(8)}
if bad:raise SystemExit('unfixed alignment entries '+repr(bad[:5]))
dst.write_bytes(out)
print('wrote',dst,'len',len(out),'delta',len(out)-len(b),'sha',hashlib.sha256(out).hexdigest())
print('entries',len(oe),'aligned_entries_changed',changed,'large_changed',large_changed,'regular_body_bytes_by_mod8',mods)
print('firstlast',oe[0]['name'],oe[-1]['name'],'trailerpos',oe[-1]['pos'])
# Check cpio tool acceptance when available.
cpio=subprocess.run(['bash','-lc','command -v cpio'],capture_output=True,text=True)
if cpio.returncode==0:
 exe=cpio.stdout.strip()
 with tempfile.TemporaryDirectory() as td:
  p=subprocess.run([exe,'-it','--quiet'],input=out,capture_output=True,cwd=td)
  print('cpio_it_rc',p.returncode,'lines',len(p.stdout.splitlines()),'stderr_tail',p.stderr[-120:])
else:
 print('cpio_tool_absent')
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=30);print(p.stdout);r.close()
