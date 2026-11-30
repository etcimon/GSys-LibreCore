import json,hashlib
p='.devin-tmp/closure-poshead/manifest.json'
m=json.load(open(p))
print(type(m).__name__, list(m.keys())[:10] if isinstance(m,dict) else 'list')
key='build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_unit.sv'
h=hashlib.sha256(open(key,'rb').read()).hexdigest()
print('newhash',h)
# recursively find dict entries that equal old sha or key mapping
if isinstance(m,dict):
 for k,v in m.items():
  if k==key:
   print('top-level key',v); m[k]=h
  elif isinstance(v,dict) and key in v:
   print('nested',k,v[key]); v[key]=h
json.dump(m,open(p,'w'),indent=2)
print('updated')
