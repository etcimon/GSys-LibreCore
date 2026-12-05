import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtinitxsstc12-800'
FW=sys.argv[2] if len(sys.argv)>2 else '/opt/testharness/runs/fw1cpu-openwrt-initxsstc12/output/fw_payload.elf'
remote=r'''
import re,bisect,collections,subprocess
TAG=TAGREP;fw=FWREP
out=subprocess.run(['/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm','-n',fw],capture_output=True,text=True).stdout
sy=[]
for ln in out.splitlines():
 p=ln.split()
 if len(p)>=3:
  try:sy.append((int(p[0],16),p[2]))
  except:pass
sy.sort();ad=[x[0] for x in sy]
def sym(pc):
 i=bisect.bisect_right(ad,pc)-1
 return sy[i][1] if i>=0 else '?'
text=open('/opt/testharness/runs/'+TAG+'/output/run-hyp8.log',errors='replace').read();rows=[]
for line in text.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
sel=[pc for c,pc in rows if 0x80000000<=pc<0x81000000]
h=collections.Counter(sym(pc) for pc in sel)
print('rows',len(rows),'low',len(sel),'last',rows[-1][0] if rows else 0)
print(h.most_common(25))
'''.replace('TAGREP',repr(TAG)).replace('FWREP',repr(FW))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=20);print(p.stdout);r.close()
