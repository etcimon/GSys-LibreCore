import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1]
r=th.Remote(th.HOST); r.start_master()
cmd=f"""/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-objdump -d /opt/testharness/runs/{TAG}/output/elf/mc_l3_stride_scan.elf 2>/dev/null | head -120"""
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
