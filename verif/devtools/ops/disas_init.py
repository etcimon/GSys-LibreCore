import subprocess
out=subprocess.run(['llvm-objdump-18','-d','--no-show-raw-insn','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
# extract sbi_init function body
lines=out.splitlines()
capture=False
buf=[]
for l in lines:
    if 'sbi_init>:' in l and 'count' not in l:
        capture=True
    elif capture and l.strip().endswith('>:') and 'sbi_init' not in l:
        break
    if capture: buf.append(l)
print('\n'.join(buf[:80]))
