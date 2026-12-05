d=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log',errors='replace').read().splitlines()
cp=[l for l in d if l.startswith('[cycprog]')]
sp=[l for l in d if l.startswith('[smt-progress]')]
print('cycprog count:', len(cp), 'smt-progress count:', len(sp))
if cp: print('cp sample:', cp[len(cp)//2][:400])
if sp: print('sp sample:', sp[len(sp)//2][:400])
