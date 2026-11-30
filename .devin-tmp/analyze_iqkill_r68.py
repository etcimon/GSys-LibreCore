# Extract every correlated record for the r68 iqleg event from the iqkill
# flowtrace witness. Run after the witness reaches/exits the 42.35-42.62M window.
import sys, re, os
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th

TAG=os.environ.get('IQKILL_TRACE_TAG','hyp8-bootwitness-iqkill-flowtrace')
TID=int(os.environ.get('IQKILL_R68_TID','23'))
LO=int(os.environ.get('IQKILL_R68_LO','42350000'))
HI=int(os.environ.get('IQKILL_R68_HI','42630000'))
r=th.Remote(th.HOST); r.start_master()
try:
    remote=f'''import re,os
path="/opt/testharness/runs/{TAG}/output/run-hyp8.log"
print("path",path,"exists",os.path.exists(path),"size",os.path.getsize(path) if os.path.exists(path) else -1)
lo={LO}; hi={HI}; tid={TID}
patterns=[
 ("alloc",re.compile(r"\[smt-flow\] alloc cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) insn=([0-9a-f]+) fu=(\d+) op=(\d+) rd=(\d+) rs1=(\d+) rs2=(\d+)")),
 ("wb",re.compile(r"\[smt-flow\] wb cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) issued=([01]) cancelled=([01]) data=([0-9a-f]+) ex=([01])")),
 ("retire",re.compile(r"\[smt-flow\] retire cycle=(\d+) port=(\d+) id=(\d+) gen=(\d+) hart=(\d+) pc=([0-9a-f]+) rd=(\d+) result=([0-9a-f]+) valid=([01]) issued=([01]) drop=([01]) ex=([01]) replay=([01])")),
 ("control",re.compile(r"\[smt-flow\] control cycle=(\d+) flush=([01]) flush_unissued=([01]) resolve=([01]) mispredict=([01]) target=([0-9a-f]+)")),
 ("operands",re.compile(r"\[smt-flow\] operands time=(\d+) port=(\d+) id=(\d+) hart=(\d+) pc=([0-9a-f]+) fu=(\d+) a=([0-9a-f]+) b=([0-9a-f]+) imm=([0-9a-f]+) forward=([01])([01])")),
]
events=[]; r68=[]; other=[]
if os.path.exists(path):
 with open(path,errors="replace") as f:
  for line in f:
   if "g6lc_r68_iqleg_head_only" in line or "head-only entry" in line:
    r68.append(line.strip()); continue
   if "[disp]" in line and (" tid="+str(tid)+" " in line or "tid="+str(tid)+" " in line):
    other.append((0,"disp",line.strip())); continue
   if "[smt-flow]" not in line: continue
   for kind,pat in patterns:
    m=pat.search(line)
    if not m: continue
    g=m.groups(); c=int(g[0])
    if not (lo-1000<=c<=hi+1000): break
    xid=int(g[2]) if kind in ("alloc","wb","retire","operands") else -1
    keep=(xid==tid) or (kind=="control" and lo<=c<=hi)
    if kind=="retire" and lo<=c<=hi and xid in (tid,(tid+1)%32,(tid-1)%32): keep=True
    if keep: events.append((c,kind,g,line.strip()))
    break
print("r68_lines")
for x in r68: print(x)
print("events_tid",tid,"count",len(events))
for c,kind,g,line in sorted(events,key=lambda z:(z[0],z[1])):
 if kind=="alloc":
  print(f"{{c}} ALLOC id={{g[2]}} gen={{g[3]}} pc={{g[5]}} insn={{g[6]}} fu={{g[7]}} op={{g[8]}} rd={{g[9]}} rs1={{g[10]}} rs2={{g[11]}}")
 elif kind=="wb":
  print(f"{{c}} WB    id={{g[2]}} gen={{g[3]}} pc={{g[5]}} issued={{g[6]}} can={{g[7]}} data={{g[8]}} ex={{g[9]}}")
 elif kind=="retire":
  print(f"{{c}} RET   id={{g[2]}} gen={{g[3]}} pc={{g[5]}} rd={{g[6]}} res={{g[7]}} valid={{g[8]}} issued={{g[9]}} drop={{g[10]}} ex={{g[11]}} replay={{g[12]}}")
 elif kind=="control":
  print(f"{{c}} CTRL  flush={{g[1]}} flushu={{g[2]}} resolve={{g[3]}} mis={{g[4]}} target={{g[5]}}")
 elif kind=="operands":
  print(f"{{c}} OPER  id={{g[2]}} pc={{g[4]}} fu={{g[5]}} a={{g[6]}} b={{g[7]}} imm={{g[8]}} fwd={{g[9]}}{{g[10]}}")
print("disp_tid_lines",len(other))
for _,_,line in other[:300]: print(line)
'''
    import base64
    enc=base64.b64encode(remote.encode()).decode()
    p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=120)
    print(p.stdout)
    if p.stderr: print('STDERR',p.stderr[-1000:])
finally:r.close()
