from pathlib import Path
p=Path('.devin-tmp/lint_main_l2pf_remote.py')
s=p.read_text()
s=s.replace("data / 'main_l2_pf'", "data / 'coh-l2-test' / 'main_l2_pf'")
p.write_text(s)
print('fixed path')
