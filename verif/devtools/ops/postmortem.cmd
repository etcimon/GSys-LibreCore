python3 - <<'PY'
from pathlib import Path
import os, subprocess, json, time
R=Path('/opt/testharness/runs')
for tag in ['hyp8-witness-zicclsmfix','hyp8-witness-zicclsm-all3','hyp8-witness-zicclsm-all4']:
 d=R/tag
 print('\n===',tag,'===')
 if not d.exists(): print('missing');continue
 for p in sorted(d.rglob('*')):
  try:
   st=p.stat()
   print('FILE',p.relative_to(d),st.st_size,time.strftime('%H:%M:%S',time.gmtime(st.st_mtime)))
  except: pass
 print('--- text tails ---')
 for p in sorted(d.rglob('*')):
  if not p.is_file() or p.stat().st_size>20_000_000: continue
  if p.suffix.lower() not in ['.log','.txt','.json','.out','.err'] and p.name not in ['exit-code','stderr','stdout']: continue
  try: txt=p.read_text(errors='replace')
  except: continue
  print('###',p.relative_to(d),'len',len(txt))
  print(txt[-2500:])
print('\n=== dmesg oom clues permitted ===')
for cmd in [['sh','-c','dmesg 2>/dev/null | tail -80 | grep -Ei "oom|killed|Variane" || true'], ['sh','-c','journalctl -k --no-pager 2>/dev/null | tail -80 | grep -Ei "oom|killed|Variane" || true']]:
 try: print(subprocess.check_output(cmd,text=True,stderr=subprocess.DEVNULL)[-4000:])
 except Exception as e: print('err',e)
print('\n=== leftover pid/procs/mem ===')
print(subprocess.check_output(['sh','-c','ps -eo pid,ppid,etime,pcpu,pmem,rss,args | grep -E "Variane|hyp8" | grep -v grep || true; free -m; uptime'],text=True))
PY
