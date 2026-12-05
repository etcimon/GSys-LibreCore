import sys,time,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG='hyp8-bootwitness-iqkill-1cpu'
LOG=f'/opt/testharness/runs/{TAG}/output/run-hyp8.log'
UART=f'/opt/testharness/runs/{TAG}/output/uart.txt'
OUT='.devin-tmp/watch_iqkill_boot.out'
seen=set()
last_progress=None
stall_polls=0
retstall_reported=False
with open(OUT,'w') as out:
 out.write('WATCH_START\n'); out.flush()
 while True:
  try:
   r=th.Remote(th.HOST); r.start_master()
   try:
    cmd=(f"python3 - <<'R'\n"
         f"import re,os\n"
         f"p='{LOG}'; u='{UART}'\n"
         f"data=open(p,errors='replace').read() if os.path.exists(p) else ''\n"
         f"ud=open(u,errors='replace').read() if os.path.exists(u) else ''\n"
         f"ms=list(re.finditer(r'\[cycprog\].*cyc=(\d+).*retired=(\d+).*last_pc=([0-9a-f]+)',data))\n"
         f"print('CYC',ms[-1].groups() if ms else None)\n"
         f"print('COUNTS',data.count('g6lc_r68_iqleg_head_only'),data.count('Oops'),data.count('%Error'),data.count('Assertion failed'),data.lower().count('kernel panic'))\n"
         f"print('UARTLEN',len(ud),'MEM',ud.find('Memory:'),'FREE',ud.find('Freeing unused'),'INIT',ud.find('Run /sbin/init'),'LOGIN',ud.find('login:'),'OOPS',ud.find('Oops'),'PANIC',ud.find('Kernel panic'))\n"
         f"print('UARTTAIL',repr(ud[-500:]))\n"
         f"R")
    p=r.run(cmd,check=False,capture=True,timeout=35)
    txt=p.stdout or ''
   finally:r.close()
   mc=re.search(r"CYC \('(\d+)', '(\d+)', '([0-9a-f]+)'\)",txt)
   cyc=int(mc.group(1)) if mc else 0; ret=int(mc.group(2)) if mc else 0; pc=mc.group(3) if mc else '0'
   for milestone in (29800000,30500000,42560218,43000000,55850000,56000000,65000000,80000000):
    if cyc>=milestone and milestone not in seen:
     seen.add(milestone); out.write(f'MILESTONE cyc={cyc} retired={ret} pc={pc} mark={milestone}\n'); out.flush()
   m=re.search(r'COUNTS (\d+) (\d+) (\d+) (\d+) (\d+)',txt)
   if m and any(int(x) for x in m.groups()):
    key='counts'+m.group(0)
    if key not in seen:
     seen.add(key); out.write('FAULTCOUNT '+m.group(0)+f' cyc={cyc} retired={ret}\n'); out.flush()
   m=re.search(r'UARTLEN (\d+) MEM (-?\d+) FREE (-?\d+) INIT (-?\d+) LOGIN (-?\d+) OOPS (-?\d+) PANIC (-?\d+)',txt)
   if m:
    for name,idx in zip(('MEM','FREE','INIT','LOGIN','OOPS','PANIC'),m.groups()[1:]):
     if int(idx)>=0 and name not in seen:
      seen.add(name); out.write(f'UART_{name} cyc={cyc} retired={ret} idx={idx}\n'); out.flush()
   # Retirement-stall detector: cycle progress without retirement over two
   # independent polls is the hard-freeze signature.
   if last_progress is None or ret != last_progress[1]:
    last_progress=(cyc,ret,pc); stall_polls=0
   elif cyc > last_progress[0] + 100000:
    stall_polls += 1
    if stall_polls >= 2 and not retstall_reported:
     retstall_reported=True
     out.write(f'RETSTALL cyc={cyc} retired={ret} pc={pc} first={last_progress[0]}
'); out.flush()
   fault_seen=any(isinstance(x,str) and x.startswith('counts') for x in seen)
   if cyc>=80000000 or retstall_reported or fault_seen:
    out.write(f'WATCH_DONE cyc={cyc} retired={ret} pc={pc}
'); out.flush(); break
  except Exception as e:
   out.write('WATCH_ERR '+repr(e)+'\n'); out.flush()
  time.sleep(120)
