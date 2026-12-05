from pathlib import Path
p = Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/rfix131a/worklog.md')
s = p.read_bytes().decode('utf-8')
s = s.replace('“PF2/WFIFO”', 'PF2/WFIFO').replace('�PF2/WFIFO�', 'PF2/WFIFO')
s = s.replace('identical to PF2 on this single-hart directed test',
              'identical to the pre-WFIFO conservative PF1/8 result on this single-hart directed test')
p.write_bytes(s.encode('utf-8'))
print('fixed labels')
