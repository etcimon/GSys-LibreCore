import subprocess
out=subprocess.run(['llvm-objdump-18','-t','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
syms=[]
for line in out.splitlines():
    p=line.split()
    if len(p)>=5 and len(p[0])==16 and p[0].startswith('0000000080'):
        try: syms.append((int(p[0],16),p[-1]))
        except: pass
syms=sorted(set(syms)); syms.sort()
def lookup(pc):
    c=[s for s in syms if s[0]<=pc]
    return c[-1] if c else (0,'?')
for pc in [0x80010ec4,0x80004bec,0x80012596,0x8000af0e,0x80004b10]:
    a,n=lookup(pc)
    print('pc %x -> %s+0x%x' % (pc,n,pc-a))
# also where are domain_finalize and platform final-init / ecall_init
for a,n in syms:
    if n in ('sbi_domain_finalize','sbi_ecall_init','sbi_hsm_init','fw_platform_init','sanitize_domain') or 'domain_finalize' in n:
        print('sym %x %s' % (a,n))
