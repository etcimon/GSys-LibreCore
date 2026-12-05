import sys,re,struct,bisect,base64,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
# load old canonical symbols
exec(open('/mnt/e/cva6/.devin-tmp/parse_kallsyms.py').read().split('for x in sys.argv')[0])
def lookup(pc):
 i=bisect.bisect_right(addrs,pc)-1
 if i<0:return '?'
 a,t,n=syms[i];return n
r=th.Remote(th.HOST);r.start_master()
remote='''import re\np="/opt/testharness/runs/hyp8-bootwitness-iqkill-canonical400/output/run-hyp8.log"\nfor x in open(p,errors="replace"):\n m=re.search(r"\[cycprog\].*cyc=(\d+).*last_pc=([0-9a-f]+)",x)\n if m: print(m.group(1),m.group(2))\n'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=30);r.close()
rows=[]
for line in p.stdout.splitlines():
 z=line.split()
 if len(z)==2 and z[0].isdigit(): rows.append((int(z[0]),int(z[1],16)))
interesting={'cache_random_seq_create','init_cache_random_seq','new_kmalloc_cache','__kmem_cache_create','kmem_cache_init','create_boot_cache'}
by=collections.defaultdict(collections.Counter)
for cyc,pc in rows:
 if cyc<55_000_000:continue
 n=lookup(pc)
 if n in interesting:by[cyc//10_000_000*10][n]+=1
print('outer sightings per 10M cycles')
for k in sorted(by):print(k,dict(by[k]))
print('last pcs')
for cyc,pc in rows[-15:]:print(cyc,hex(pc),lookup(pc))
