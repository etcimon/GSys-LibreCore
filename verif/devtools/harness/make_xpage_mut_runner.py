from pathlib import Path
s=Path('.devin-tmp/run_l3_pf_xpage_prod_remote.py').read_text()
needle="'-DPF_MSHR_RESERVE_VAL=1',"
assert needle in s
s=s.replace(needle, "'-DPF_MSHR_RESERVE_VAL=1', '-DG6LC_MUT_PF_NO_XPAGE_CONTINUE',")
# Mutant is expected to reproduce the no-continuation baseline rather than PASS a different oracle.
s=s.replace('L3PF_XPAGE_PROD_REMOTE_PASS','L3PF_XPAGE_MUT_REMOTE_PASS')
Path('.devin-tmp/run_l3_pf_xpage_mut_remote.py').write_text(s)
print('mut runner written')
