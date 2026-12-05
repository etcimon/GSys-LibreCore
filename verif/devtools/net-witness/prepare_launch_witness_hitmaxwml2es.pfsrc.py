import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG = 'hyp8-witness-hitmaxwml2es-l2pfevict-l3d8q0'
SRC = '/opt/testharness/src/closure-mc-hitmaxwml2es-l2pfevict-l3d8q0'
BASE = '/opt/testharness/src/closure-mc-l3pf4xpgqr'
RUN = f'/opt/testharness/runs/{TAG}'

files = [
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv',
 'core/include/config_pkg.sv',
 'core/include/build_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv',
 'corev_apu/src/g6lc_cluster.sv',
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/coherence/g6lc_coherence_hub.sv',
 'corev_apu/coherence/g6lc_coherence_hub.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_pf.sv',
 'corev_apu/l2_cache/g6lc_l2_pf.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv',
 'corev_apu/l2_cache/g6lc_l2_top.sv',
 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l3_cache/g6lc_server_prefetcher.sv',
 'corev_apu/l3_cache/g6lc_server_prefetcher.sv',
]

launch = f'''#!/usr/bin/env bash
set -euo pipefail
RUN_DIR={RUN}
SRC_DIR={SRC}
MODEL_DIR="$RUN_DIR/output/model"
mkdir -p "$MODEL_DIR"
exec >"$RUN_DIR/output/build_driver.log" 2>&1
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] start {TAG} build (run704 fixes + W FIFO + L3 PF dist4/maxout4/quiet2 + telemetry + cross-page continuation + quiet separation + transient-MSHR retry + L2PrefetchEn+L2MshrDepth4+warm-evict L2 prefetch + hit-gated contiguous-watermark no-redundant-rearm + experimental early-beat fill forwarding + L3 distance8/maxout8/quiet0 + bypass R arbitration fix)"
cd "$SRC_DIR"
export CVA6_REPO_DIR="$SRC_DIR"
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export VLT_HOME=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_INSTALL_DIR="$VLT_HOME"
export VERILATOR_ROOT="$VLT_HOME/runtime"
export SOFT_LADDER_VERLIB="$MODEL_DIR"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_mc
export SOFT_LADDER_BUILD_VLT_FLAVOUR=g6lc
export SOFT_LADDER_BUILD_THREADS=2
export SOFT_LADDER_BUILD_JOBS=4
export HYP8_BUILD_PGO=0
export HYP8_BUILD_ALLOW_NOPGO=1
export HYP8_BUILD_TUNING=auto
export HYP8_BUILD_OPT=-O2
export HYP8_BUILD_OPT_SLOW=-O1
export HYP8_BUILD_MARCH=native
export HYP8_BUILD_CLOCK_SKIP=auto
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] BUILD COMPLETE sha=$(sha256sum "$MODEL_DIR/Variane_testharness" | awk '{{print $1}}')"
echo "BUILD_COMPLETE" > "$RUN_DIR/results.json"
'''

local_launch = Path('.devin-tmp/launch_witness_l3pf4xpgqr.sh')
local_launch.write_text(launch)

r = th.Remote(th.HOST)
r.start_master()
try:
    pre = r.run(f'(test -d {SRC} || cp -a {BASE} {SRC}) && mkdir -p {RUN}/output && echo COPY_OK', check=False, capture=True, timeout=120)
    print(pre.stdout)
    if pre.returncode != 0:
        raise SystemExit(f'copy/setup failed rc={pre.returncode}: {pre.stderr}')
    for rel in files:
        src = Path(rel)
        if not src.is_file():
            raise SystemExit(f'missing local file {rel}')
        d = '/'.join(rel.split('/')[:-1])
        mk = r.run(f'mkdir -p {SRC}/{d}', check=False, capture=True, timeout=30)
        if mk.returncode != 0:
            raise SystemExit(f'mkdir failed for {d}: {mk.stderr}')
        r.push(src, f'{SRC}/{rel}')
    # Measurement-only L3 source-split telemetry: replace the canonical TB with
    # the observer variant so future hit-ratio evidence separates demand-fill
    # from L2-prefetch-fill lookups. No DUT logic changes.
    tb = Path('.devin-tmp/g6lc_testharness.pfsrc.sv')
    if not tb.is_file():
        raise SystemExit('missing .devin-tmp/g6lc_testharness.pfsrc.sv')
    r.push(tb, f'{SRC}/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv')
    # Witness-only hit-gated contiguous-watermark no-redundant-rearm stream
    # engine: overwrite both copies after the canonical files above.
    wm = Path('.devin-tmp/g6lc_l2_pf.watermarkhybrid.clean.sv')
    if not wm.is_file():
        raise SystemExit('missing .devin-tmp/g6lc_l2_pf.watermarkhybrid.clean.sv')
    for rel in [
        'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_pf.sv',
        'corev_apu/l2_cache/g6lc_l2_pf.sv',
    ]:
        r.push(wm, f'{SRC}/{rel}')
    # Witness-only early-beat fill forwarding: overwrite both shared cache
    # copies after the canonical files above. The watermark stream engine remains active;
    # only the fill-serve datapath is additionally experimental.
    es = Path('.devin-tmp/g6lc_l2_top.earlyserve_clean.sv')
    if not es.is_file():
        raise SystemExit('missing .devin-tmp/g6lc_l2_top.earlyserve_clean.sv')
    for rel in [
        'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv',
        'corev_apu/l2_cache/g6lc_l2_top.sv',
    ]:
        r.push(es, f'{SRC}/{rel}')
    # Shared-L2 warm-evict prefetch experiment: patch only the witness
    # closure's cluster instantiation. Canonical RTL remains constrained.
    for local, rel in [
        (Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv'), 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv'),
        (Path('corev_apu/src/g6lc_cluster.sv'), 'corev_apu/src/g6lc_cluster.sv'),
    ]:
        if not local.is_file():
            raise SystemExit(f'missing {local}')
        d = '/'.join(rel.split('/')[:-1])
        mk = r.run(f'mkdir -p {SRC}/{d}', check=False, capture=True, timeout=30)
        if mk.returncode != 0:
            raise SystemExit(f'mkdir failed for {d}: {mk.stderr}')
        r.push(local, f'{SRC}/{rel}')
    # Enable the already-implemented shared-L2 prefetcher only in the copied
    # witness closure. The repository config remains at the evidence-backed
    # L3-only operating point until directed SQL cycles prove this experiment.
    cfg_local = Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv').read_text()
    for required in ["L2PrefetchEn: bit'(1)", "L2MshrDepth: unsigned'(4)", "L2PfEvictEn: bit'(1)", "L3PfDistance: unsigned'(8)", "L3PfMaxOutstanding: unsigned'(8)", "L3PfQuiet: unsigned'(0)"]:
        if required not in cfg_local:
            raise SystemExit(f'missing canonical hitmax config field {required}')
    tmp_cfg = Path('.devin-tmp/g6lc64_hyp8_mc_config_pkg.l2pfm4.sv')
    tmp_cfg.write_text(cfg_local)
    r.push(tmp_cfg, f'{SRC}/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv')
    r.push(local_launch, f'{RUN}/launch.sh')
    st = r.run(f'chmod +x {RUN}/launch.sh && cd {RUN} && nohup ./launch.sh >/dev/null 2>&1 & echo LAUNCH_PID=$!', check=False, capture=True, timeout=30)
    print(st.stdout)
    if st.returncode != 0:
        raise SystemExit(f'launch failed rc={st.returncode}: {st.stderr}')
finally:
    r.close()
print(f'LAUNCHED {TAG}')
