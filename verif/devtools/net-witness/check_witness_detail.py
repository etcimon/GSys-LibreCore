import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
integs=['hyp8-witness-l3d8q0xpgqr-fsarb','hyp8-witness-hitmax-l2pfevict-l3d8q0','hyp8-witness-l3pf4xpgqr-l2pfevict','hyp8-witness-l3pf4xpgqr-l2es']
inner="""
import glob,os,subprocess
integs=%r
for t in integs:
 d=f'/opt/testharness/runs/{t}/output/model'
 objs=glob.glob(d+'/*.o')
 cpp=glob.glob(d+'/*.cpp')
 print(t,'bin',os.path.exists(d+'/Variane_testharness'),'objs',len(objs),'cpp',len(cpp))
print('PROCS')
p=subprocess.run(['ps','-eo','pid,stat,etimes,pcpu,comm,args'],capture_output=True,text=True)
for line in p.stdout.splitlines():
 if ('verilator_bin' in line or 'hyp8-witness-' in line or 'make' in line) and 'grep' not in line:
  print(line[:180])
""" % (integs,)
cmd="python3 - <<'Q'\n"+inner+"\nQ"
r=th.Remote(th.HOST)
try:
 r.start_master();p=r.run(cmd,check=False,capture=True,timeout=20);print(p.stdout);print(p.stderr[-300:],file=sys.stderr)
finally:r.close()
