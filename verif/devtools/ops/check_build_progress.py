import os, time, glob
run='/opt/testharness/runs/hyp8-witness-l3pf4xpgqr/output/model'
objs=glob.glob(run+'/**/*.o',recursive=True)
print('objs',len(objs),'binary',os.path.exists(run+'/Variane_testharness'))
log='/opt/testharness/runs/hyp8-witness-l3pf4xpgqr/output/build_driver.log'
print('mtime_age',time.time()-os.path.getmtime(log) if os.path.exists(log) else -1)
os.system("tail -8 /opt/testharness/runs/hyp8-witness-l3pf4xpgqr/output/model/build.log 2>/dev/null")
os.system("ps -eo pcpu,comm --sort=-pcpu | head -8")
