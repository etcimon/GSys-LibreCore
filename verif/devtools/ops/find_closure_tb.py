import os
base='/opt/testharness/src/closure-mc-l3pf4xpgqr'
for root,ds,fs in os.walk(base):
 if 'g6lc_testharness.sv' in fs:
  p=os.path.join(root,'g6lc_testharness.sv')
  s=open(p,errors='replace').read()
  print(p,'usehit',s.count('l3_pf_usehit'),'usemerge',s.count('l3_pf_usemerge'))
