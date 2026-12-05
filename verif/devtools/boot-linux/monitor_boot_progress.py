import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
import time,re,datetime
pairs=[('zfast','/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzfast500/output/'),('sstc12','/opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshzsstc12-500/output/')]
print('MONITOR_BOOT_START',datetime.datetime.now().isoformat(),flush=True)
end=time.time()+600
while time.time()<end:
 vals=[]
 for name,path in pairs:
  try:
   run=open(path+'run-hyp8.log',errors='replace').read();uart=open(path+'uart.txt',errors='replace').read()
   ms=re.findall(r'cyc=(\d+) hart=0 retired=(\d+)',run)
   flags=''.join(['U' if 'Unpacking initramfs' in uart else '-','R' if 'Run /init' in uart else '-','S' if 'access tty' in uart else '-','T' if 'sstc extension' in uart else '-'])
   vals.append(name+':c'+(str(round(int(ms[-1][0])/1e6,2)) if ms else '?')+'/L'+str(uart.count(chr(10)))+'/'+flags)
  except Exception:vals.append(name+':err')
 print('STATE',' '.join(vals),flush=True)
 if any('S' in x or 'R' in x for x in vals):break
 time.sleep(60)
print('MONITOR_BOOT_END',flush=True)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=680);print(p.stdout);r.close()
