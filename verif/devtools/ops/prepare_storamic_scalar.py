from pathlib import Path

# 1. Give the scalar hyp8 flist the same Storamic source closure as the mc flist.
root = Path('/mnt/e/cva6') if Path('/mnt/e/cva6').exists() else Path('.').resolve()
mc = root/'verif/regress/remote/hyp8/Flist.hyp8_mc_sim'
sc = root/'verif/regress/remote/hyp8/Flist.hyp8_sim'
mc_lines = mc.read_text().splitlines()
start = mc_lines.index('# hyp8 FO4-redesigned Storamic subsystem + SoC attach/checkpoint adapters')
end = mc_lines.index('${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_ai_dram_backend.sv', start)
block = '\n'.join(mc_lines[start:end]) + '\n'
old = '''# Storamic AXI/AXIL type package: g6lc_ai_dram_backend.sv and
# g6lc_testharness.sv reference g6lc_storamic_pkg:: types unconditionally;
# all storamic module instances stay behind G6LCCfg.Storamic*En generates.
${CVA6_REPO_DIR}/build-platform/workspace/hyp/hyp_redesign_storamic_8fo4/rtl/include/g6lc_storamic_pkg.sv
'''
new_comment = '''# hyp8 FO4-redesigned Storamic subsystem + SoC attach/checkpoint adapters.
# The scalar target needs the complete set too: G6LC_STORAMIC_CKPT selects the
# native checkpoint composition, not merely the unconditionally referenced
# g6lc_storamic_pkg type package.
'''
def patch_flist(path):
    s = path.read_text()
    if 'g6lc_storamic_native_providers.sv' in s:
        print('flist already complete', path)
        return
    assert old in s, f'scalar storamic stub not found in {path}'
    s = s.replace(old, new_comment + '\n'.join(block.splitlines()[1:]) + '\n', 1)
    path.write_text(s)
    print('patched flist', path)

patch_flist(sc)

# 2. Saturate large checkpoint timeout calculations instead of wrapping int unsigned.
th = root/'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv'
s = th.read_text()
old = '''  localparam int unsigned STORAMIC_CKPT_BYTES = STORAMIC_CKPT_WORDS * 8;
  localparam int unsigned STORAMIC_CKPT_FLASH =
      ((2 * STORAMIC_CKPT_BYTES + 128 + 511) / 512) * 512 + 4096;
'''
new = '''  localparam int unsigned STORAMIC_CKPT_BYTES = STORAMIC_CKPT_WORDS * 8;
  localparam int unsigned STORAMIC_CKPT_FLASH =
      ((2 * STORAMIC_CKPT_BYTES + 128 + 511) / 512) * 512 + 4096;
  // int unsigned cannot represent words*256 for a full 256 MiB boot-memory
  // window. Saturate rather than wrap: the largest representable timeout is
  // still far above the legal 32-cycle/word minimum.
  localparam int unsigned STORAMIC_CKPT_TIMEOUT =
      (64'(STORAMIC_CKPT_WORDS) * 64'd256 > 64'hffff_ffff)
          ? 32'hffff_ffff
          : int'(64'(STORAMIC_CKPT_WORDS) * 64'd256);
'''
if new not in s:
    assert old in s, 'testharness ckpt constants not found'
    s = s.replace(old, new, 1)
old = '.CkptTimeoutCycles(STORAMIC_CKPT_WORDS * 256)'
newp = '.CkptTimeoutCycles(STORAMIC_CKPT_TIMEOUT)'
if newp not in s:
    assert old in s, 'testharness timeout parameter not found'
    s = s.replace(old, newp, 1)
th.write_text(s)
print('patched timeout saturation', th)

at = root/'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_attach.sv'
s = at.read_text()
old = '''  // 0 selects the legal minimum save/restore timeout for the model window.
  localparam int unsigned CkptTimeoutEff =
      CkptTimeoutCycles != 0 ? CkptTimeoutCycles : (ModelWords * 32 + 64);
'''
new = '''  // 0 selects the legal minimum save/restore timeout for the model window.
  // Evaluate that minimum in 64 bits and saturate the int unsigned parameter:
  // large boot-memory windows otherwise wrap before the legality check can
  // compare them against the media copy length.
  localparam int unsigned CkptTimeoutMin =
      (64'(ModelWords) * 64'd32 + 64'd64 > 64'hffff_ffff)
          ? 32'hffff_ffff
          : int'(64'(ModelWords) * 64'd32 + 64'd64);
  localparam int unsigned CkptTimeoutEff =
      CkptTimeoutCycles != 0 ? CkptTimeoutCycles : CkptTimeoutMin;
'''
if new not in s:
    assert old in s, 'attach timeout fallback not found'
    s = s.replace(old, new, 1)
at.write_text(s)
print('patched timeout minimum saturation', at)
