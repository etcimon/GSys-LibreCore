from pathlib import Path
Path('.devin-tmp/coh-l2-test/tb/tb_g6lc_l3_pf_xpage_hyp8.sv').write_bytes(Path('verif/tb/l2/tb_g6lc_l3_pf_xpage_hyp8.sv').read_bytes())
s=Path('.devin-tmp/run_l3_pf_ewt_remote.py').read_text()
s=s.replace('tb_g6lc_l3_pf_ewt_hyp8 (positive warm-set L3 eWT PF + G6LC_MUT_L3_PF_NO_WARM_EVICT)','tb_g6lc_l3_pf_xpage_hyp8 (positive cross-page L3 PF continuation + disable mutant)')
s=s.replace('tb_g6lc_l3_pf_ewt_hyp8.sv','tb_g6lc_l3_pf_xpage_hyp8.sv')
s=s.replace("'--top-module', 'tb_g6lc_l3_pf_ewt_hyp8',","'--top-module', 'tb_g6lc_l3_pf_xpage_hyp8',")
s=s.replace("return subprocess.run([str(mdir / 'tb')], capture_output=True, text=True, timeout=60)","return subprocess.run([str(mdir / 'tb'), '+pf_spacing=2'], capture_output=True, text=True, timeout=60)")
marker="assert p.returncode == 0 and 'PASS tb_g6lc_l3_pf_ewt_hyp8' in p.stdout, 'positive failed'"
idx=s.index(marker)
head=s[:idx]
new=head+"""assert p.returncode == 0 and 'PASS tb_g6lc_l3_pf_xpage_hyp8' in p.stdout, 'positive failed'

m = run('mut_no_xpage', ['-DG6LC_MUT_PF_NO_XPAGE_CONTINUE'])
print('MUT_NO_XPAGE:', (m.stdout + m.stderr).strip()[:500])
assert m.returncode != 0 and 'FAIL L3_PF_XPAGE_EARLY_HITS' in (m.stdout + m.stderr), 'xpage mutation not caught'

print('L3_PF_XPAGE_REMOTE_LEAF_PASS')
"""
Path('.devin-tmp/run_l3_pf_xpage_leaf_remote.py').write_text(new)
print('xpage leaf runner written')
