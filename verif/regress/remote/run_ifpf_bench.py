#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""I-fetch-prefetch A/B bench: compile+run selected multicore/*.S programs on an
already-built hyp8 model and report the model's cycle count for each.

Mirrors run_hyp8_mc_directed.py's compile/run/grade path but for an arbitrary
HYP8_BENCH list of .S basenames (default: the IPC-001 probes). Cycle counts are
deterministic (functional sim), so En=1 vs En=0 deltas isolate the feature.

  HYP8_INT_TAG    integration run tag whose model to run (required)
  HYP8_BENCH      space-separated .S basenames under the multicore dir
  HYP8_MC_SRC     source dir override (default TH_DATA_DIR/multicore)
  HYP8_MC_LINKLD  linker script (default TH_DATA_DIR/common/link_verilator.ld)
  HYP8_MAX_CYCLES per-test cycle budget (default 6000000; big stream needs headroom)
  HYP8_BENCH_DEFS extra -D defines applied to every bench
"""
import hashlib, json, os, re, shutil, subprocess, sys
from pathlib import Path

RUNS = Path('/opt/testharness/runs')
RISCV = '/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3'
GCC_FLAGS = ['-march=rv64imafdc_zicsr_zifencei', '-mabi=lp64d',
             '-mcmodel=medany', '-O2', '-nostdlib', '-nostartfiles']

def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def grade_model(text, rc, timed_out):
    """Require a completed benchmark, not just a zero primary-hart exit."""
    banner = re.search(r'\*\*\* (SUCCESS|FAILED) \*\*\* \(tohost = (\d+)\) after (\d+) cycles', text)
    pe = re.search(r'\[mc_verdict\] program exit code (\d+)', text)
    prog = int(pe.group(1)) if pe else None
    code = banner.group(2) if banner else None
    if timed_out:
        state = 'timeout'
    elif '%Error' in text or '%Fatal' in text:
        state = 'fail'
    elif 'cycle budget reached' in text or '(cycle budget)' in text or '*** TERMINATED' in text:
        state = 'incomplete'
    elif '[mc_verdict] FAIL:' in text or code in ('126', '127'):
        state = 'peer_anomaly'
    elif not banner:
        state = 'incomplete'
    elif (banner.group(1) == 'FAILED' and code == '125' and '[mc_verdict] HELD:' in text
          and prog == 0 and rc in (0, 125, 250)):
        state = 'pass'
    elif banner.group(1) == 'SUCCESS' and code == '0' and rc == 0 and prog in (None, 0):
        state = 'pass'
    else:
        state = 'fail'
    return {'state': state, 'cycles': int(banner.group(3)) if banner else None,
            'progExit': prog, 'tohostVal': code, 'modelRc': rc}

def main():
    out = Path(os.environ['TH_OUT_DIR'])
    tag = os.environ.get('HYP8_INT_TAG')
    assert tag, 'HYP8_INT_TAG required'
    budget = int(os.environ.get('HYP8_MAX_CYCLES', '6000000'))
    data = Path(os.environ.get('TH_DATA_DIR', out / 'data'))
    src_dir = Path(os.environ.get('HYP8_MC_SRC', data / 'multicore'))
    link_ld = Path(os.environ.get('HYP8_MC_LINKLD', data / 'common' / 'link_verilator.ld'))
    intdir = RUNS / tag / 'output'
    results = json.loads((intdir / 'results.json').read_text())
    model = intdir / 'model' / 'Variane_testharness'
    assert model.is_file(), f'model missing: {model}'
    assert results['status'] == 'build_complete' and results['build']['rc'] == 0
    model_sha = digest(model)
    assert link_ld.is_file(), f'linker script missing: {link_ld}'

    gcc = f'{RISCV}/bin/riscv-none-elf-gcc'
    nm = f'{RISCV}/bin/riscv-none-elf-nm'
    base_defs = [f'-D{d}' for d in os.environ.get('HYP8_BENCH_DEFS', '').split()]
    benches = os.environ.get('HYP8_BENCH',
        'ifpf_stream.S mc_boot_sanity.S').split()
    elf_dir = out / 'elf'; elf_dir.mkdir(exist_ok=True)

    summary = {'intTag': tag, 'modelSha256': model_sha, 'benches': {}}
    rc_all = 0
    for src_name in benches:
        src = src_dir / src_name
        name = src_name[:-2] if src_name.endswith('.S') else src_name
        if not src.is_file():
            summary['benches'][name] = {'state': 'no_source'}
            print(f'{name}: NO_SOURCE {src}'); rc_all = 1; continue
        elf = elf_dir / f'{name}.elf'
        bld = out / f'{name}.gcc.log'
        cmd = [gcc, *GCC_FLAGS, *base_defs, '-T', str(link_ld),
               '-o', str(elf), str(src)]
        with bld.open('w') as fh:
            p = subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT,
                               cwd=src_dir, timeout=600)
        entry = {'src': src_name, 'rc': p.returncode}
        if p.returncode != 0 or not elf.is_file():
            entry['state'] = 'build_fail'; summary['benches'][name] = entry
            print(f'{name}: BUILD_FAIL'); rc_all = 1; continue
        syms = subprocess.run([nm, '-n', str(elf)], capture_output=True,
                              text=True).stdout
        tohost = [l for l in syms.splitlines() if l.endswith(' tohost')]
        if not tohost:
            entry['state'] = 'no_tohost'; summary['benches'][name] = entry
            print(f'{name}: NO_TOHOST'); rc_all = 1; continue
        entry['tohost'] = '0x' + format(int(tohost[0].split()[0], 16), 'x')
        log = out / f'{name}.log'
        model_cmd = (['stdbuf', '-oL'] if shutil.which('stdbuf') else []) + [str(model)]
        run_cmd = [*model_cmd, f"+tohost_addr={entry['tohost']}", '+debug_disable',
                   f'+max-cycles={budget}', str(elf)]
        timed_out = False
        # +cycle-count prints the final cycle tally; +smt_cyc_progress=N emits a
        # heartbeat every N cycles so a long fetch-bound stream shows it is
        # advancing rather than silently wedged. Both are opt-in plusargs the
        # testharness allowlists.
        extra = []
        if os.environ.get('HYP8_BENCH_CYCLE_COUNT', '1') != '0':
            extra.append('+cycle-count')
        prog = os.environ.get('HYP8_BENCH_CYC_PROGRESS', '')
        if prog:
            extra.append(f'+smt_cyc_progress={prog}')
        # Per-instruction trace files (trace_hart_*.dasm, iti/encaps.traces,
        # trace_rvfi_*.dasm, axiprobe_rvfi.txt) are written unconditionally and
        # cost a few % of host time plus heavy I/O; on multi-hundred-K-cycle
        # fetch-bound benches that dominates wall time. +core_notrace drops the
        # core/ITI/encaps set, +rvfi_notrace the RVFI set. Both keep tohost and
        # cycle-count intact. Default ON for speed; set HYP8_BENCH_TRACE=1 to
        # keep traces for per-PC forensics.
        if os.environ.get('HYP8_BENCH_TRACE', '0') != '1':
            extra += ['+core_notrace', '+rvfi_notrace']
        try:
            with log.open('w') as fh:
                p = subprocess.run(run_cmd + extra, stdout=fh,
                                   stderr=subprocess.STDOUT,
                                   cwd=out, timeout=7200)
        except subprocess.TimeoutExpired:
            timed_out = True
            p = subprocess.CompletedProcess(run_cmd, 124, '', '')
        text = log.read_text(errors='replace') if log.is_file() else ''
        entry.update(grade_model(text, p.returncode, timed_out))
        entry['log'] = log.name
        state = entry['state']
        if state != 'pass': rc_all = 1
        summary['benches'][name] = entry
        blob = json.dumps(summary, indent=2)
        (out / 'ifpf-bench-results.json').write_text(blob)
        (out / 'smokes-results.json').write_text(blob)
        print(f"{name}: {state} cycles={entry['cycles']} progExit={entry['progExit']} "
              f"tohost={entry.get('tohostVal')}", flush=True)
    (out / 'ifpf-bench-results.json').write_text(json.dumps(summary, indent=2))
    (out / 'smokes-results.json').write_text(json.dumps(summary, indent=2))
    npass = sum(1 for t in summary['benches'].values() if t.get('state') == 'pass')
    print(f'ifpf-bench: {npass}/{len(benches)} pass on {tag}')
    return rc_all

if __name__ == '__main__':
    sys.exit(main())
