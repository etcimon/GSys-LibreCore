import sys,base64,posixpath,subprocess,shutil
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
from pathlib import Path
r=th.Remote(th.HOST); r.start_master()
work='/opt/testharness/runs/native-regs-lint-src'
base='/opt/testharness/runs/hyp8-net-netboot22s-gbxtrain-pgo-build/output/source'
files=[
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_native_regs.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_native_regs.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep64.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_port64.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch.sv'),
 ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_switch64.sv'),
 ('verif/regress/remote/hyp8/Flist.hyp8_sim','verif/regress/remote/hyp8/Flist.hyp8_sim'),
]
try:
    print('preparing remote lint tree')
    r.run(f'rm -rf {work} && cp -a {base} {work}',check=True,capture=True,timeout=60)
    for local,remote in files:
        lp=Path(local)
        scp=[shutil.which("scp") or "scp", *r.base_opts(), str(lp), f"{r.host}:{work}/{remote}"]
        cp=None
        for attempt in range(4):
            cp=subprocess.run(scp,capture_output=True,text=True)
            if cp.returncode == 0: break
        if cp is None or cp.returncode: raise RuntimeError("scp failed "+remote+": "+cp.stdout+cp.stderr)
        print("pushed",remote,lp.stat().st_size)
    script=f'''set -u
VLT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
cd {work}
export CVA6_REPO_DIR={work}
export VERILATOR_ROOT=$VLT/runtime
export VPATH=$VLT/runtime/include:{work}
runone() {{
  mode="$1"; width="$2"; log="/opt/testharness/runs/native-regs-mode${{mode}}-lint.log"
  echo native-regs-lint-start mode=$mode width=$width $(date -Is) >"$log"
  $VLT/bin/verilator --lint-only --no-timing --assert \
    -GNetDataWidth=$width -GNetPhyMode=$mode \
    -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal \
    -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME \
    -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style \
    --top-module g6lc_soc_top \
    -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt >>"$log" 2>&1
  rc=$?
  err=$(grep -c '%Error' "$log" 2>/dev/null || echo 0)
  echo rc=$rc errors=$err mode=$mode width=$width $(date -Is) >>"$log"
  echo native_mode${{mode}}_rc=$rc errors=$err
  return $rc
}}
runone 4 64
rc4=$?
runone 0 8
rc0=$?
echo native_lints_rc4=$rc4 rc0=$rc0
exit $((rc4 || rc0))
'''
    p=r.run(script,check=False,capture=True,timeout=240)
    print(p.stdout)
    print(p.stderr)
    print('remote rc',p.returncode)
finally:
    r.close()
