import re, glob
src = open('verif/regress/remote/hyp8/hyp8_tb.cpp').read()
paths = set()
for m in re.finditer(r'G6LC_CVA6_C[01](?:_PUB)?\(\s*([A-Za-z_][A-Za-z0-9_]*(?:__DOT__[A-Za-z_][A-Za-z0-9_]*)+)\s*\)', src):
    paths.add(m.group(1))
print("distinct paths:", len(paths))
members = set()
for h in glob.glob('/home/etcim/cva6-remote-runs/hyp8-r127aes3fix-aes3-aggregate-t4/model/*.h'):
    try: txt = open(h, errors='replace').read()
    except: continue
    for mm in re.finditer(r'__PVT__[A-Za-z0-9_]+', txt):
        members.add(mm.group(0))
print("member tokens:", len(members))
bad = []
for p in sorted(paths):
    want = '__PVT__' + p
    if want in members: continue
    bra = sum(1 for m in members if m.startswith(want + '__BRA__'))
    bad.append((p, bra))
print("paths whose __PVT__ member is ABSENT:", len(bad))
for p,n in bad[:80]:
    print(f"  BRA={n:3d}  {p}")
