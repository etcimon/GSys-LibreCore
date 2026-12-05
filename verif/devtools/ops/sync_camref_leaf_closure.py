from pathlib import Path
import json,hashlib
root=Path('/mnt/e/cva6')
closure=root/'.devin-tmp/closure-poshead'
files=[
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/ooo/g6lc_lsq_cam_bank.sv',
 'verif/tb/core/tb_g6lc_lsq_zicclsm_hyp8.sv',
 'verif/tb/core/tb_g6lc_ras_depth_hyp8.sv',
 'verif/tb/core/tb_g6lc_lsq_cam_xwref_hyp8.sv',
]
man=json.loads((closure/'manifest.json').read_text())
for rel in files:
 data=(root/rel).read_bytes()
 dst=closure/rel
 dst.parent.mkdir(parents=True,exist_ok=True)
 dst.write_bytes(data)
 sha=hashlib.sha256(data).hexdigest()
 print(rel,'sha',sha,'bytes',len(data),'old',man['files'].get(rel))
 man['files'][rel]=sha
(closure/'manifest.json').write_text(json.dumps(man,indent=2)+'\n')
print('manifest updated')
