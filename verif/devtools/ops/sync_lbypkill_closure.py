from pathlib import Path
import json,hashlib
root=Path('/mnt/e/cva6')
closure=root/'.devin-tmp/closure-poshead'
files=[
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/lsu_bypass.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_store_unit.sv',
]
man=json.loads((closure/'manifest.json').read_text())
for rel in files:
 src=root/rel
 dst=closure/rel
 data=src.read_bytes()
 dst.write_bytes(data)
 sha=hashlib.sha256(data).hexdigest()
 old=man['files'].get(rel) if isinstance(man.get('files'),dict) else None
 print(rel,'sha',sha,'old',old,'bytes',len(data))
 if isinstance(man.get('files'),dict):
  man['files'][rel]=sha
# tolerate alternate manifest layouts
if 'inputs' in man and isinstance(man['inputs'],dict):
 for rel in files:
  if rel in man['inputs']:
   man['inputs'][rel]=hashlib.sha256((root/rel).read_bytes()).hexdigest()
(closure/'manifest.json').write_text(json.dumps(man,indent=2)+'\n')
print('manifest updated')
