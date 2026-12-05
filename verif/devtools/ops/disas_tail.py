import subprocess, re
out=subprocess.run(['llvm-objdump-18','-d','--no-show-raw-insn','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
lines=out.splitlines()
infn=False
rows=[]
for l in lines:
    if '<sbi_init>:' in l: infn=True; continue
    if infn:
        if l.strip().endswith('>:') and '<sbi_init' not in l: break
        m=re.match(r'\s*([0-9a-f]+):\s+(.*)',l)
        if m: rows.append((int(m.group(1),16),m.group(2)))
for a,t in rows:
    if 0x800009a0<=a<0x80000f60 and ('jal' in t or 'jalr' in t):
        print('%x %s'%(a,t))
