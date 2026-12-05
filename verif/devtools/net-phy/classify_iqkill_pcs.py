import sys,base64,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
remote=r'''
import re,collections
p='/opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/run-hyp8.log'
ms=[]
for x in open(p,errors='replace'):
 m=re.search(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',x)
 if m: ms.append((int(m.group(1)),int(m.group(2)),int(m.group(3),16)))
def cls(pc):
 if 0xffffffff802bd000 <= pc < 0xffffffff802c3200: return 'blake2s_compress'
 if 0xffffffff80361962 <= pc < 0xffffffff80361b1a: return 'try_to_generate_entropy'
 if 0xffffffff80361b1a <= pc < 0xffffffff80361c04: return 'wait_for_random_bytes'
 if 0xffffffff80361c04 <= pc < 0xffffffff80362300: return 'random_core_other'
 if 0xffffffff80361200 <= pc < 0xffffffff80361962: return 'random_extract_get'
 if 0xffffffff80657000 <= pc < 0xffffffff80660000: return 'libmem_string'
 if 0xffffffff80800000 <= pc < 0xffffffff80820000: return 'early_kernel_808'
 if pc < 0xffffffff80100000: return 'low_kernel_or_opensbi'
 return 'other'
c=collections.Counter(cls(pc) for _,_,pc in ms)
print('n',len(ms),'classes')
for k,v in c.most_common(): print(k,v)
print('transitions last40')
for row in ms[-40:]: print(row[0],row[1],hex(row[2]),cls(row[2]))
print('first after memory approx')
for row in ms:
 if row[0]>55000000:
  print(row[0],hex(row[2]),cls(row[2]));
  if row[0]>55500000: break
'''
enc=base64.b64encode(remote.encode()).decode()
p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=60)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-400:])
r.close()
