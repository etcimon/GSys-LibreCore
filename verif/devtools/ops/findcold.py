import subprocess, re
out=subprocess.run(['llvm-objdump-18','-t','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
for line in out.splitlines():
    if 'coldboot' in line or ('sbi_init' in line and 'count' not in line) or 'init_cold' in line:
        print(line.strip())
