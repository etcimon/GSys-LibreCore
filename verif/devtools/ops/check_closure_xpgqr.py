from pathlib import Path
base=Path('/opt/testharness/src/closure-mc-l3pf4xpgqr')
for rel,keys in [
 ('corev_apu/tb/g6lc_testharness.sv',['l3_pf_usehit','l3_pf_usemerge']),
 ('corev_apu/l2_cache/g6lc_l2_top.sv',['train_miss_i','pf_retry_mshr']),
 ('corev_apu/l2_cache/g6lc_l2_pf.sv',['train_xcont','train_miss_i'])]:
 p=base/rel
 print(rel, p.exists())
 if p.exists():
  s=p.read_text(errors='replace')
  for k in keys: print(' ',k,s.count(k))
