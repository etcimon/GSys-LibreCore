from pathlib import Path
import json,hashlib,shutil
root=Path('.').resolve()
src=root/'.devin-tmp/closure-poshead'
dst=root/'.devin-tmp/closure-poshead-storamic'
assert src.is_dir(), src
assert not dst.exists(), f'{dst} already exists; refusing to overwrite evidence'
shutil.copytree(src,dst)
# Patch scalar flist in the acceptance-derived closure, preserving its exact
# acceptance-specific defines/content outside the Storamic source block.
mc=dst/'verif/regress/remote/hyp8/Flist.hyp8_mc_sim'
sc=dst/'verif/regress/remote/hyp8/Flist.hyp8_sim'
mc_lines=mc.read_text().splitlines()
start=mc_lines.index('# hyp8 FO4-redesigned Storamic subsystem + SoC attach/checkpoint adapters')
end=mc_lines.index('${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_dram_backend.sv',start)
entries='\n'.join(mc_lines[start+1:end])+'\n'
old='''# Storamic AXI/AXIL type package: g6lc_ai_dram_backend.sv and
# g6lc_testharness.sv reference g6lc_storamic_pkg:: types unconditionally;
# all storamic module instances stay behind G6LCCfg.Storamic*En generates.
${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_storamic_8fo4/rtl/include/g6lc_storamic_pkg.sv
'''
new='''# hyp8 FO4-redesigned Storamic subsystem + SoC attach/checkpoint adapters.
# Scalar checkpoint builds need the complete composition: G6LC_STORAMIC_CKPT
# instantiates the native endpoint, providers, model media, boot recovery and
# IO/virtio modules, not merely the unconditionally referenced type package.
'''+entries
s=sc.read_text();assert old in s
sc.write_text(s.replace(old,new,1))
# Copy the two timeout-overflow fixes from the live hyp workspace. These files
# otherwise matched the acceptance closure byte-for-byte before this change.
for rel in [
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_attach.sv',
]:
 data=(root/rel).read_bytes();(dst/rel).write_bytes(data)
# Update manifest hashes for every changed file.
manp=dst/'manifest.json';man=json.loads(manp.read_text())
changed=[]
for rel,sha in list(man['files'].items()):
 p=dst/rel
 if not p.is_file(): raise SystemExit(f'missing closure file {rel}')
 got=hashlib.sha256(p.read_bytes()).hexdigest()
 if got!=sha:
  man['files'][rel]=got;changed.append((rel,sha,got))
manp.write_text(json.dumps(man,indent=2)+'\n')
print('closure',dst,'files',len(man['files']),'changed',len(changed))
for rel,oldsha,newsha in changed: print(rel,oldsha[:12],newsha[:12])
