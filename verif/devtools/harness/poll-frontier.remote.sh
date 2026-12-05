python3 - <<'PY'
from pathlib import Path
import re,time,subprocess
R=Path('/opt/testharness/runs')
print('utc',time.strftime('%H:%M:%S',time.gmtime()))
for ln in subprocess.check_output(['ps','-eo','pid,etime,pcpu,args'],text=True).splitlines():
 if 'hyp8-witness-zicclsm' in ln and 'grep' not in ln: print('PROC',ln[:230])
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 p=R/tag/'output/run-hyp8.log'
 txt=p.read_text(errors='replace') if p.exists() else ''
 cycs=[]
 for pat in [r'\[stall-census\] periodic cyc=(\d+)',r'\[cycprog\].*?cyc=(\d+)']:
  cycs += [int(x) for x in re.findall(pat,txt)]
 print(tag,'size',p.stat().st_size if p.exists() else 0,'mtime',time.strftime('%H:%M:%S',time.gmtime(p.stat().st_mtime)) if p.exists() else '-','maxcyc',max(cycs) if cycs else 0,'cross14.5',bool(cycs and max(cycs)>=14500000),'uart',txt.lower().count('[uart]'),'linux','Linux version' in txt,'tohost','tohost' in txt)
 # boot stall ret at max census
 rows=[]
 for ln in txt.splitlines():
  if '[stall-census] periodic' in ln and 'gen_core[0]' in ln and 'hart=0 ' in ln:
   m=re.search(r'cyc=(\d+).*?\bret=(\d+).*?ipc=([0-9.]+)',ln)
   if m: rows.append((int(m.group(1)),int(m.group(2)),m.group(3)))
 print(' bootstall',rows[-5:])
PY
