import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote('ovh_calltorch')
work='/opt/testharness/runs/rxcsum-soc-mode0-lint-src'
log='/opt/testharness/runs/rxcsum-soc-mode0-lint.log'
base='/opt/testharness/runs/hyp8-net-netboot24-featfix-pgo-build/output/source'
root=Path('E:/cva6')
netbase='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/'
files=[
 netbase+'g6lc_net_csum16x8.sv',
 netbase+'g6lc_net_txq.sv',
 netbase+'g6lc_net_rx_csum16x8.sv',
 netbase+'g6lc_net_rxq.sv',
 netbase+'g6lc_net_native_regs.sv',
 netbase+'g6lc_net_virtio_mmio.sv',
 netbase+'g6lc_net_virtio_port.sv',
 netbase+'g6lc_net_virtio_port64.sv',
 netbase+'g6lc_net_virtio_switch.sv',
 netbase+'g6lc_net_virtio_switch64.sv',
 netbase+'g6lc_net_soc_ep.sv',
 netbase+'g6lc_net_soc_ep64.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
 'verif/regress/remote/hyp8/Flist.hyp8_sim',
]
try:
    r.run(f'rm -rf {work} && cp -a {base} {work}', check=True)
    import subprocess
    for rel in files:
        remote=work+'/'+rel
        parent=remote.rsplit('/',1)[0]
        r.run('mkdir -p '+parent, check=True)
        cp=subprocess.run(['scp',*r.base_opts(),str(root/rel),r.host+':'+remote],check=False)
        if cp.returncode:
            raise SystemExit('scp failed for '+rel)
    script=f'''set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
cd {work}
export CVA6_REPO_DIR={work}
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:{work}
echo rxcsum-mode0-lint-start $(date -Is) >{log}
$VLT/bin/verilator --lint-only --no-timing --assert \
  -GNetDataWidth=32 -GNetPhyMode=0 \
  -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
  -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
  -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
  --top-module g6lc_soc_top \
  -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>{log} 2>&1
rc=$?
err=$(grep -c '%Error' {log} 2>/dev/null || echo 0)
warn=$(grep -c '%Warning' {log} 2>/dev/null || echo 0)
echo rc=$rc errors=$err warnings=$warn $(date -Is) >>{log}
echo rxcsum_mode0_lint_rc=$rc errors=$err warnings=$warn
if test $rc -ne 0; then grep '%Error' {log} | head -30; fi
exit $rc
'''
    cp=r.run(script,check=False,capture=True,timeout=180)
    print(cp.stdout)
    print('rc',cp.returncode)
finally:
    r.close()
