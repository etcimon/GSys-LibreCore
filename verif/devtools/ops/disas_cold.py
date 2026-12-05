import subprocess
out=subprocess.run(['llvm-objdump-18','-d','--no-show-raw-insn','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
lines=out.splitlines()
capture=False
buf=[]
for l in lines:
    if '<sbi_init>:' in l:
        capture=True
    elif capture and l.strip().endswith('>:') and '<sbi_init' not in l:
        break
    if capture: buf.append(l)
# print coldboot path (offset 0x190 onwards)
for l in buf:
    import re
    m=re.match(r'\s*80000([89ab][0-9a-f]{2}):',l)
    if m: print(l)
