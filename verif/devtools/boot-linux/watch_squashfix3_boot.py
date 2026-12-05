import sys,time,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-bootwitness-squashfix3-1cpu'
r=th.Remote(th.HOST); r.start_master()
print('WATCH_SQUASHFIX3_BOOT_START',flush=True)
try:
  while True:
    cmd=f"echo CYC; grep cycprog /opt/testharness/runs/{TAG}/output/run-hyp8.log 2>/dev/null | tail -1; echo UART; cat /opt/testharness/runs/{TAG}/output/uart.txt 2>/dev/null | tail -80; echo PROC; pgrep -af 'hyp8-integ-poshead-squashfix3.*fw_payload' | head -2"
    p=r.run(cmd,check=False,capture=True,timeout=25)
    out=p.stdout or ''
    m=re.search(r'cyc=(\d+)',out); cyc=int(m.group(1)) if m else 0
    sig=[]
    for s in ['Unable to handle kernel paging request','Oops','panic','Run /sbin/init','Freeing unused kernel','login:','Kernel panic']:
      if s in out: sig.append(s)
    print('WATCH_STATE',cyc,sig,flush=True)
    if sig or cyc>=35500000 or 'fw_payload' not in out:
      print('WATCH_FINAL_BEGIN',flush=True)
      print(out[-12000:],flush=True)
      print('WATCH_FINAL_END',flush=True)
      break
    time.sleep(75)
finally:
  try:r.close()
  except Exception:pass
