from pathlib import Path
import re
roots=[Path('/opt/testharness/runs'),Path('/opt/testharness/smt2pkg')]
seen=set(); count=0
for root in roots:
 for p in list(root.glob('fw1cpu-*/output/fw_payload.elf'))+list(root.glob('out-openwrt-*/opensbi-build/platform/fpga/ariane/firmware/fw_payload.elf')):
  try:b=p.read_bytes()
  except:continue
  i=b.find(b'initcall_blacklist=')
  if i<0:continue
  s=b[i:i+1100].split(b'\0',1)[0]
  try:t=s.decode('ascii','replace')
  except:continue
  if t in seen:continue
  seen.add(t);count+=1
  print('FILE',p,'LEN',len(t))
  print(t[:1000])
  print('---')
  if count>=12:raise SystemExit
print('COUNT',count)
