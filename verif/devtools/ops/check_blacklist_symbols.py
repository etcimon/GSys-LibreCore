from pathlib import Path
import re
b=Path('/opt/testharness/smt2pkg/netboot-netbootw22nozero/builder.py').read_text()
m=re.search(r'safe_blacklist = \(\n((?:\s+"[^"]*",?\n)+)\s*\)',b)
if not m:
 print('NO_MATCH'); raise SystemExit
s=''.join(re.findall(r'"([^"]+)"',m.group(1)))
names=[x for x in s.split(',') if x]
syms=set()
for line in Path('/opt/testharness/v2e-min/openwrt.kallsyms.fixed2').read_text().splitlines():
 syms.add(line.split(' ',2)[2])
missing=[x for x in names if x not in syms]
present=[x for x in names if x in syms]
print('count',len(names),'present',len(present),'missing',len(missing))
print('MISSING',','.join(missing))
print('PRESENT',','.join(present))
print('missing_len_with_commas',sum(len(x)+1 for x in missing))
