import json, os, subprocess
base='/opt/testharness/runs/mc-directed-l3pf4xpg-t1/output'
print('RESULT')
try:
 d=json.load(open(base+'/mc-directed-results.json'))
 print(list(d.get('tests',{})))
 for name in d.get('tests',{}):
  t=d['tests'][name]
  print(name,t.get('state'),t.get('cycles'),t.get('kind'),t.get('rc'))
  for v in t.get('verdict',[]):
   if 'mc_cache' in v or 'l3_pf' in v or 'l2_' in v or 'hub_' in v: print(' ',v)
except Exception as e: print('ERR',e)
print('PROCS')
os.system("pgrep -af 'auto_ingest|auto_directed|xpgqr' | head -12")
print('SCANLOG')
os.system("grep -E 'mc_cache|l3_pf|l2_hit|l2_miss|hub_aw' /opt/testharness/runs/mc-directed-l3pf4xpg-t1/output/mc_l3_stride_scan.log 2>/dev/null | tail -20")
