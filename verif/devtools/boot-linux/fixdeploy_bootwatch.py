from pathlib import Path
p=Path('.devin-tmp/deploy_bootwatch.py')
s=p.read_text()
s=s.replace("cyc,ret,pc=(map(int,ms[-1].groups()[:2])+(ms[-1].group(3),)) if ms else (0,0,'0')","cyc,ret,pc=(int(ms[-1].group(1)),int(ms[-1].group(2)),ms[-1].group(3)) if ms else (0,0,'0')")
p.write_text(s)
