import sys,base64,os,subprocess,time
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
OLD='hyp8-bootwitness-camref-openwrtblshx32n-500'
NEW='hyp8-bootwitness-camref-openwrtblshm32-500'
SHA='fe34a8f9563e84d0b2c2520da97f6cf4bcd955b898eaf561fe52a27fc998a5e4'
r=th.Remote(th.HOST);r.start_master()
p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+OLD+' 2>&1 | tail -3',capture=True,check=False,timeout=60);print('ingest old:',p.stdout)
remote='''
import json,os,signal
tag='hyp8-bootwitness-camref-openwrtblshx32n-500'
try:
 w=json.load(open('/opt/testharness/runs/'+tag+'/output/witness.json'));pid=int(w.get('pid',0));print('old pid',pid)
 if pid:
  os.kill(pid,signal.SIGTERM);print('old stopped')
except Exception as e: print('stop error',repr(e))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print('stop:',p.stdout)
maxcyc=500000000
plus=f'+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats'
cmd=['python3','verif/regress/remote/testharness_proxy.py','--timeout','0','py','--tag',NEW,'--threads','1','--env','HYP8_ALLOW_OVERLAP=1','--env','HYP8_INT_TAG=hyp8-integ-poshead-camref2','--env',f'HYP8_FW_SHA256={SHA}','--env','HYP8_TOHOST=0x80041730','--env',f'HYP8_MAX_CYCLES={maxcyc}','--env','HYP8_PLUSARGS='+plus,'verif/regress/remote/run_hyp8_witness.py']
env=dict(os.environ);env.pop('SSH_AUTH_SOCK',None);env.pop('SSH_AGENT_PID',None)
print('launch',NEW,SHA)
subprocess.run(cmd,cwd='/mnt/e/cva6',env=env,check=False)
time.sleep(5)
# Replace the retired tag in the active automation scripts and restart them.
remote2='''
import os,signal,re,subprocess,time
old='hyp8-bootwitness-camref-openwrtblshx32n-500';new='hyp8-bootwitness-camref-openwrtblshm32-500'
for fn in ['/tmp/auto-ingest-active.sh','/tmp/bootwatch_active.py','/tmp/autostop-diag.py']:
 try:
  s=open(fn).read()
  if old in s:
   open(fn,'w').write(s.replace(old,new));print('updated',fn)
  elif new in s: print('already',fn)
  else: print('tag absent',fn)
 except Exception as e: print('update error',fn,repr(e))
for pat in ['auto-ingest-active.sh','bootwatch_active.py','autostop-diag.py']:
 out=subprocess.run(['pgrep','-f',pat],capture_output=True,text=True).stdout.split()
 for x in out:
  try:
   if int(x)!=os.getpid():os.kill(int(x),signal.SIGTERM);print('killed',pat,x)
  except Exception as e: print('kill error',pat,x,repr(e))
time.sleep(1)
subprocess.Popen(['bash','/tmp/auto-ingest-active.sh'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
subprocess.Popen(['python3','/tmp/bootwatch_active.py'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
subprocess.Popen(['python3','/tmp/autostop-diag.py'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)
print('automation restarted')
'''
enc=base64.b64encode(remote2.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print('automation:',p.stdout)
p=r.run('ps -eo pid,args | grep -E "bootwatch|auto-ingest|autostop|run-hyp8" | grep -v grep | tail -20',capture=True,check=False,timeout=15);print('ps:',p.stdout)
r.close()
