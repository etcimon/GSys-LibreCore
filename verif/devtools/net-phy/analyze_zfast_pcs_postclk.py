import sys,re,bisect,collections,struct
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
exec(open('.devin-tmp/analyze_canonical2500_pcs.py').read().split('r=th.Remote')[0])
r=th.Remote(th.HOST);r.start_master();p=r.run('cat /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzfast500/output/run-hyp8.log 2>/dev/null',capture=True,check=False,timeout=20);r.close()
rows=[]
for line in p.stdout.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=\d+ last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2),16)))
syms=load_syms();sel=[(c,pc) for c,pc in rows if c>=100000000];hc=collections.Counter(pc for c,pc in sel);hs=collections.Counter()
for pc,n in hc.items():s,off=symfor(syms,pc);hs[s]+=n
print('samples',len(sel),'symbols',hs.most_common(10));print('exact',[(hex(pc),symfor(syms,pc),n) for pc,n in hc.most_common(8)])
