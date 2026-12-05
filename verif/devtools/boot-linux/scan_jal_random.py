import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
from pathlib import Path
b=Path('/opt/testharness/runs/fw1cpu-fasttime/output/fw_payload.elf').read_bytes()[0x27000:]
base=0xffffffff80000000
hits=[]
for j in range(0,len(b)-4,2):
 w=int.from_bytes(b[j:j+4],'little')
 if (w&0x7f)!=0x6f: continue
 imm=((w>>31)&1)<<20 | ((w>>12)&0xff)<<12 | ((w>>20)&1)<<11 | ((w>>21)&0x3ff)<<1
 if imm&(1<<20): imm-=1<<21
 pc=base+j; tgt=(pc+imm)&0xffffffffffffffff
 if 0xffffffff80360c00<=tgt<0xffffffff80362100:
  hits.append((pc,tgt,w))
print('hits',len(hits))
for pc,t,w in hits[:100]: print(hex(pc),'->',hex(t),hex(w))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=50)
print(p.stdout);print(p.stderr[-300:])
r.close()
