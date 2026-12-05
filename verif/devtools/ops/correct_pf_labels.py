from pathlib import Path

p = Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/rfix131a/worklog.md')
s = p.read_text(encoding='utf-8')
marker = '## 2026-11-26 — first completed full-scan PF SQL result and PF4 write/read comparison'
head, tail = s.split(marker, 1)
tail = tail.replace('PF2/WFIFO', 'PF1/8+WFIFO').replace('WFIFO/PF2', 'WFIFO/PF1/8')
tail = tail.replace('vs PF2', 'vs PF1/8').replace('than PF2', 'than PF1/8')
tail = tail.replace('PF2/PF4', 'PF1/8-PF4').replace('run719 PF2', 'run719 PF1/8')
tail = tail.replace('PF2 3606', 'PF1/8 3606')
insert = '''
Provenance correction: remote closure inspection shows that the witness previously called “PF2/WFIFO” in this section actually used `L2PfDistance=2, L2PfMaxOutstanding=1, L2PfQuiet=8` (the conservative PF1/8 operating point plus WFIFO), not the abandoned `2/2/2` experiment. All scan/write-read comparisons here therefore compare **PF1/8+WFIFO** against **PF4/4/2+WFIFO**; no full-system `2/2/2` SQL evidence exists because that build was invalidated and abandoned before use.
'''
if 'Provenance correction: remote closure inspection shows that the witness previously called' not in tail:
    tail = tail.replace('- Forced re-ingest of `mc-directed-wfifo-t1`', insert + '\n- Forced re-ingest of `mc-directed-wfifo-t1`', 1)
p.write_text(head + marker + tail, encoding='utf-8')
print('corrected pf labels')
