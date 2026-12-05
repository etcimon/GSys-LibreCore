import subprocess, re
out=subprocess.run(['llvm-objdump-18','-d','--no-show-raw-insn','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
lines=out.splitlines()
infn=False
rows=[]
for l in lines:
    if '<sanitize_domain>:' in l: infn=True; continue
    if infn:
        if l.strip().endswith('>:') and '<sanitize_domain' not in l: break
        m=re.match(r'\s*([0-9a-f]+):\s+(.*)',l)
        if m: rows.append((int(m.group(1),16),m.group(2)))
print('rows', len(rows))
for a,t in rows:
    if 'jal' in t or 'jalr' in t: print('%x %s'%(a,t))
# what is at +0x162
base=rows[0][0] if rows else 0
print('base %x; +0x162 = %x' % (base, base+0x162))
for a,t in rows:
    if base+0x150<=a<=base+0x170: print('NEAR: %x %s'%(a,t))
