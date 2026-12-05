from pathlib import Path
s=Path('.devin-tmp/run_l3_pf_xpage_trace_remote.py').read_text()
needle="'-DPF_MSHR_RESERVE_VAL=1',"
assert needle in s
s=s.replace(needle, "'-DPF_MSHR_RESERVE_VAL=1', '-DG6LC_PF_XPAGE_CONTINUE',")
Path('.devin-tmp/run_l3_pf_xpage_cont_remote.py').write_text(s)
print('cont runner written')
