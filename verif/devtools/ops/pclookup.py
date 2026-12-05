import subprocess
out=subprocess.run(['llvm-objdump-18','-t','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
syms=[]
for line in out.splitlines():
    p=line.split()
    if len(p)>=5 and len(p[0])==16 and p[0].startswith('0000000080'):
        try: syms.append((int(p[0],16),p[-1]))
        except: pass
syms=sorted(set(syms))
syms.sort()
def lookup(pc):
    c=[s for s in syms if s[0]<=pc]
    return c[-1] if c else (0,'?')
# pcs of interest: post-banner non-scan pcs + scan-region boundaries
for pc in [0x800049dc,0x80004b36,0x8000af0e,0x800124e0,0x80012878,0x80012964,0x80012b06,0x80012c1a,0x80014188,0x80007340]:
    a,n=lookup(pc)
    print('pc %x -> %s+0x%x' % (pc,n,pc-a))
print()
# scan region symbols
lo,hi=0x80012400,0x80014500
print('--- symbols in scan region:')
for a,n in syms:
    if lo<=a<hi: print('%x %s'%(a,n))
