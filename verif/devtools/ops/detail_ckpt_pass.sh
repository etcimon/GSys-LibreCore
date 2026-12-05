python3 - <<'PY'
import json,os,hashlib
for f in ['/opt/testharness/runs/storamic-056099bf7707/output/native-ckpt-w2.json','/opt/testharness/runs/storamic-c53a18704013/output/native-ckpt-l2l3.json']:
 d=json.load(open(f));print('\nFILE',f,'mtime',os.path.getmtime(f),'sha',hashlib.sha256(open(f,'rb').read()).hexdigest())
 print('verdict',d.get('verdict'),'srcsha',d.get('src_tar_sha256'),'tools',d.get('tools'))
 for k,v in d.get('cases',{}).items():
  print('case',k, {x:v.get(x) for x in ['rc','cycles','retired','sha256','sim_log','build_log'] if x in v}, 'keys',list(v)[:8])
 print('mutants')
 for k,v in d.get('mutants',{}).items():print(k,{x:v.get(x) for x in ['expected','observed','ok','rc','reason','status'] if x in v},'keys',list(v)[:8])
PY
