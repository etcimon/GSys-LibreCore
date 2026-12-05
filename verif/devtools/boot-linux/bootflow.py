import subprocess
# find symbols around the banner print and post-banner init in fw_payload.elf
out=subprocess.run(['riscv64-unknown-elf-objdump','-t','/opt/testharness/runs/localmc-stage/output/fw_payload.elf'],capture_output=True,text=True).stdout
syms=[]
for line in out.splitlines():
    parts=line.split()
    if len(parts)>=4 and parts[0].startswith('800'):
        try:
            addr=int(parts[0],16)
            syms.append((addr,parts[-1]))
        except: pass
syms.sort()
# functions of interest
for a,n in syms:
    if any(k in n for k in ['init_coldboot','sbi_init','banner','platform_print','sbi_console','fdt_parse','irqchip','timer_init','ipi_init','serial','domain_init','hsm_init']):
        print('%x %s' % (a,n))
