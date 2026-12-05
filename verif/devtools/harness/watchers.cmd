python3 - <<'PY'
import subprocess, os
out=subprocess.check_output(['ps','-eo','pid,ppid,etime,pcpu,args'],text=True)
for ln in out.splitlines():
 if any(x in ln for x in ['watcher','ingest','hyp8-witness-zicclsm','hyp8-zicclsm-all-t4']) and 'grep' not in ln:
  print(ln[:500])
PY
