import sys,re,struct,bisect,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

def load(path,numpos):
 b=open(path,'rb').read();num=struct.unpack_from('<Q',b,numpos)[0]
 pos=numpos+8;names=[]
 for i in range(num):
  n=b[pos];raw=b[pos+1:pos+1+n].decode('ascii');pos+=1+n;names.append(raw)
 mark=(pos+7)&~7;nm=(num+255)//256;offpos=(mark+nm*4+7)&~7
 endoff=offpos+num*4;basepos=(endoff+7)&~7;base=struct.unpack_from('<Q',b,basepos)[0]
 offs=struct.unpack_from('<'+str(num)+'i',b,offpos)
 sy=sorted((base+off,name[0],name[1:]) for name,off in zip(names,offs))
 return sy,[x[0] for x in sy]
TABLES={
 'old':('/home/etcim/cva6-remote-runs/payload-fasttime/payload_kernel.bin',0xc00368),
 'norand':('/home/etcim/cva6-remote-runs/openwrt-norand/Image/Image-openwrt-norand-product',0xe00368),
}
def table(kind):
 sy,addrs=load(*TABLES[kind])
 def lookup(pc):
  i=bisect.bisect_right(addrs,pc)-1
  if i<0:return '?'
  a,t,n=sy[i];return n+'+'+hex(pc-a)
 return lookup

def main(tag,kind):
 lookup=table(kind)
 r=th.Remote(th.HOST);r.start_master()
 remote='''import re\np="/opt/testharness/runs/'''+tag+'''/output/run-hyp8.log"\nfor x in open(p,errors="replace"):\n m=re.search(r"\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)",x)\n if m: print(m.group(1),m.group(2),m.group(3))\n'''
 enc=base64.b64encode(remote.encode()).decode()
 p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30)
 r.close()
 rows=[]
 for line in p.stdout.splitlines():
  z=line.split()
  if len(z)==3 and z[0].isdigit():rows.append((int(z[0]),int(z[1]),int(z[2],16)))
 print('n',len(rows),'symbols',kind)
 for cyc,ret,pc in rows[-35:]:
  print(f'{cyc/1e6:8.2f}M ret={ret} pc={pc:x} {lookup(pc) if pc>=0xffffffff80000000 else "opensbi/low"}')
if __name__=='__main__':
 main(sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-iqkill-openwrt-norand',sys.argv[2] if len(sys.argv)>2 else 'norand')
