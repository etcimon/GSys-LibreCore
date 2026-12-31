#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""hyp8 firmware witness launcher: run the frozen OpenSBI(+Linux) ELF on an
integration run's isolated model, DETACHED (setsid), so the proxy session can
return and the run is collected later with `testharness_proxy.py pull`.

  HYP8_INT_TAG    integration run tag (model under its output/model)
  HYP8_FW_SHA256  sha256 of the frozen fw_payload.elf to run (located under
                  /opt/testharness/runs; identity is checked, not assumed)
  HYP8_TOHOST     nm-derived address, or 0 for boot-only firmware without tohost
  HYP8_MAX_CYCLES budget (default 60000000)
  HYP8_TIME_OUT   RVFI tracer timeout (default: HYP8_MAX_CYCLES)
  HYP8_PLUSARGS   extra plusargs; an explicit +time_out=<n> there wins
  HYP8_WAIT_PIDS  optional comma-separated PIDs: the model starts once ANY
                  of them has exited (queue a run behind live witnesses on a
                  shared host instead of oversubscribing its cores)

The launch record (witness.json) carries model sha, ELF sha, argv and pid.
A witness is a gate, never a search signal (P1): classify only from its own
positive milestones in run-hyp8.log.
"""
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

RUNS = Path('/opt/testharness/runs')
NM = Path('/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-nm')


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def verify_tohost(elf, requested, extra):
    if any(arg.startswith('+tohost_addr') for arg in extra):
        raise ValueError('set tohost only through HYP8_TOHOST')
    symbols = subprocess.run([str(NM), '--defined-only', str(elf)],
                             capture_output=True, text=True, check=True).stdout
    addresses = [int(line.split()[0], 16) for line in symbols.splitlines()
                 if line.endswith(' tohost')]
    if not addresses and int(requested, 16) == 0:
        return '0'
    if len(addresses) != 1 or not addresses[0] or addresses[0] != int(requested, 16):
        raise ValueError(f'expected one ELF tohost at {requested}, found {addresses}')
    return hex(addresses[0])


def main():
    out = Path(os.environ['TH_OUT_DIR'])
    tag = os.environ['HYP8_INT_TAG']
    want = os.environ['HYP8_FW_SHA256']
    tohost = os.environ['HYP8_TOHOST']
    budget = os.environ.get('HYP8_MAX_CYCLES', '60000000')
    timeout = os.environ.get('HYP8_TIME_OUT', budget)
    extra = os.environ.get('HYP8_PLUSARGS', '').split()
    explicit_timeouts = [x.split('=', 1)[1] for x in extra if x.startswith('+time_out=')]
    if explicit_timeouts:
        timeout = explicit_timeouts[-1]
        timeout_args = []
    else:
        timeout_args = [f'+time_out={timeout}']
    intdir = RUNS / tag / 'output'
    model = intdir / 'model' / 'Variane_testharness'
    assert model.is_file(), f'model missing: {model}'
    results = json.loads((intdir / 'results.json').read_text())
    build = results['build']
    if (results['status'] != 'build_complete' or build['rc'] != 0
            or build.get('compilerDepChecked') is not True
            or build.get('runtimeDepChecked') is not True
            or build['compilerDepSha256'] != results['verilatorBinSha256']):
        raise ValueError('witness requires a completed, identity-verified build')
    if sha(model) != results['build']['modelSha256']:
        raise ValueError('witness model does not match build identity')
    elf = None
    for cand in sorted(RUNS.glob('*/output/**/fw_payload.elf')):
        if sha(cand) == want:
            elf = cand
            break
    assert elf is not None, f'no fw_payload.elf with sha {want} under {RUNS}'
    tohost = verify_tohost(elf, tohost, extra)
    nm_sha = sha(NM)
    # Line-buffer the model's stdout: these witnesses run for days and every
    # diagnostic ([cycprog]/[hang]/[stall-census]) goes through stdio -> a
    # block-buffered run-hyp8.log, leaving the run blind until ~1.5M cycles or
    # exit. `stdbuf -oL` streams heartbeats in real time when coreutils is
    # present (it always is on the harness image); fall back to direct exec.
    if shutil.which('stdbuf'):
        launch_model = ['stdbuf', '-oL', str(model)]
    else:
        launch_model = [str(model)]
    cmd = [*launch_model, f'+tohost_addr={tohost}', '+debug_disable',
           f'+max-cycles={budget}', *timeout_args, *extra, str(elf)]
    log = out / 'run-hyp8.log'
    wait = [w for w in os.environ.get('HYP8_WAIT_PIDS', '').split(',') if w]
    assert all(w.isdecimal() for w in wait), 'HYP8_WAIT_PIDS must be PIDs'
    launch = cmd
    if wait:
        # exec keeps the recorded PID: the waiting shell becomes the model
        alive = ' && '.join(f'[ -d /proc/{w} ]' for w in wait)
        launch = ['bash', '-c',
                  f'while {alive}; do sleep 60; done; exec "$@"',
                  'hyp8-witness-wait', *cmd]
    with log.open('w') as logf:
        p = subprocess.Popen(launch, stdout=logf, stderr=subprocess.STDOUT,
                             cwd=out, start_new_session=True)
    (out / 'witness.json').write_text(json.dumps({
        'intTag': tag, 'modelSha256': results['build'].get('modelSha256'),
        'nativeTuning': results['build'].get('nativeTuning'),
        'elf': str(elf), 'elfSha256': want, 'tohost': tohost, 'nmSha256': nm_sha,
        'bootOnly': tohost == '0', 'compilerSha256': build['compilerDepSha256'],
        'argv': cmd, 'pid': p.pid,
        'budget': budget, 'timeOut': timeout, 'waitPids': wait}, indent=2))
    print(f'launched pid={p.pid} model={results["build"].get("modelSha256")} elf={elf}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
