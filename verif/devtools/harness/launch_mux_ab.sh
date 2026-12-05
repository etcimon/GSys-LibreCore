cat > /tmp/clkskip-work/run_mux_ab.py <<'PY'
#!/usr/bin/env python3
import concurrent.futures, hashlib, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, '/tmp/clkskip-work/verif/regress/remote')
from g6lc_pack_generated_rows import lower_mux_rows

M = Path('/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model')
ELF = Path('/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf')
OUT = Path('/tmp/clkskip-work/mux-ab')
OUT.mkdir(parents=True, exist_ok=True)
SRC = OUT / 'src'
OBJ = OUT / 'obj'
SRC.mkdir(exist_ok=True)
OBJ.mkdir(exist_ok=True)

def sha256(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()

# 1. Extract exact compile command template & link command from pgo-phase2.log
log_text = (M / 'pgo-phase2.log').read_text(errors='replace')
m_cc = re.search(
    r'^(?:ccache\s+)?(/opt/testharness/toolchains/gcc-[^\n]+?)\s+-c\s+-o\s+'
    r'Vg6lc_testharness_g6lc_core__pi37__DepSet_h53a8106c__111\.o\s+\S+$',
    log_text, re.M
)
assert m_cc, 'could not find compile template in pgo-phase2.log'
cc_prefix = m_cc.group(1)
# Remove -MMD so we don't write .d files into M
cc_prefix = re.sub(r'\s+-MMD\b', '', cc_prefix)

m_ld = re.search(r'^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$', log_text, re.M)
assert m_ld, 'could not find link command in pgo-phase2.log'
ld_cmd = m_ld.group(1)

hdr = (M / 'Vg6lc_testharness_g6lc_core__pi37.h').read_text()
tus = [l.strip() for l in open('/tmp/clkskip-work/mux_tus.txt') if l.strip()]

rewritten = []
total_rows = 0
bytes_saved = 0
for p in tus:
    base = os.path.basename(p)
    tuned = M / 'hyp8-packed-tiled' / base
    src_path = tuned if tuned.is_file() else Path(p)
    src = src_path.read_text()
    out, n = lower_mux_rows(src, hdr)
    if n:
        dst_cpp = SRC / base
        dst_cpp.write_text(out)
        rewritten.append((base, dst_cpp, n))
        total_rows += n
        bytes_saved += len(src) - len(out)

print(f'[mux-ab] rewritten {len(rewritten)} TUs, {total_rows} mux rows, {bytes_saved:,} bytes saved', flush=True)

# 2. Compile rewritten TUs in parallel (-j4)
def compile_one(item):
    base, dst_cpp, _ = item
    obj = OBJ / (base[:-4] + '.o')
    # Add -I<M>/hyp8-packed-tiled in case g6lc_column_tile.h is included
    cmd = f"{cc_prefix} -I{M}/hyp8-packed-tiled -c -o {obj} {dst_cpp}"
    r = subprocess.run(cmd, shell=True, cwd=str(M), capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"compile failed {base}: {r.stderr[-400:]}")
    return obj

t0 = time.time()
objs = []
with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
    for obj in ex.map(compile_one, rewritten):
        objs.append(obj)
print(f'[mux-ab] compiled {len(objs)} objs in {time.time()-t0:.1f}s', flush=True)

# 3. Copy archive, replace the 118 .o members, relink private binary
cand_a = OUT / 'Vg6lc_testharness__ALL.a'
shutil.copy2(M / 'Vg6lc_testharness__ALL.a', cand_a)
subprocess.run(['ar', 'r', str(cand_a), *[str(o) for o in objs]], check=True)
cand_bin = OUT / 'Variane_testharness'
ld_cand = ld_cmd.replace('Vg6lc_testharness__ALL.a', str(cand_a)).replace('-o Variane_testharness', f'-o {cand_bin}')
subprocess.run(ld_cand, shell=True, cwd=str(M), check=True)
print(f'[mux-ab] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs ctl {(M/"Variane_testharness").stat().st_size:,} B)', flush=True)

# 4. Run interleaved AB / BA / AB with perf stat + RVFI trace comparison
ctl_bin = M / 'Variane_testharness'
order = [('1A', ctl_bin), ('1B', cand_bin), ('2B', cand_bin), ('2A', ctl_bin), ('3A', ctl_bin), ('3B', cand_bin)]
results = []
ref_traces = None
ref_cyc = None
for tag, binary in order:
    rdir = OUT / f'run_{tag}'
    if rdir.exists(): shutil.rmtree(rdir)
    rdir.mkdir()
    perf_csv = rdir / 'perf.csv'
    t0 = time.monotonic()
    cmd = [
        'taskset', '-c', '2,4',
        'perf', 'stat', '-x,', '-o', str(perf_csv),
        '-e', 'instructions:u,cycles:u',
        str(binary),
        '+tohost_addr=0x80001000', '+debug_disable', '+max-cycles=200000',
        '+rvfi_cycle_stamp', str(ELF)
    ]
    proc = subprocess.run(cmd, cwd=str(rdir), capture_output=True, text=True)
    wall = time.monotonic() - t0
    if proc.returncode != 0:
        raise RuntimeError(f'{tag} failed rc={proc.returncode}: {proc.stderr[-300:]}\n{proc.stdout[-300:]}')
    # Parse cycles from stdout
    m_cyc = re.search(r'cycles=(\d+)|at cycle (\d+)|PASS.*cycle[= ](\d+)', proc.stdout + proc.stderr)
    # Also parse metrics json or stdout
    (rdir / 'sim.log').write_text(proc.stdout + '\n' + proc.stderr)
    traces = {p.name: sha256(p) for p in sorted(rdir.glob('trace_rvfi_*.dasm'))}
    if not traces:
        traces = {p.name: sha256(p) for p in sorted(rdir.glob('trace_*.log'))}
    # Extract cycle count from trace or stdout
    cyc = None
    for pat in (r'Simulated\s+(\d+)\s+cycles', r'cycles[=:\s]+(\d+)', r'cycle\s+(\d+)'):
        mc = re.search(pat, proc.stdout + proc.stderr)
        if mc: cyc = int(mc.group(1)); break
    # Parse perf.csv
    ev = {}
    for line in perf_csv.read_text().splitlines():
        parts = line.split(',')
        if len(parts) >= 3 and parts[0].isdigit():
            ev[parts[2].strip()] = int(parts[0])
    if ref_traces is None:
        ref_traces = traces
        ref_cyc = cyc
    else:
        assert traces == ref_traces, f'RVFI trace mismatch on {tag}!'
        assert cyc == ref_cyc, f'cycle mismatch on {tag}: {cyc} vs {ref_cyc}'
    row = dict(tag=tag, arm='A' if tag.endswith('A') else 'B', wall_s=round(wall, 4),
               cycles=cyc, cyc_per_s=round(cyc / wall, 2) if cyc else None,
               instructions_u=ev.get('instructions:u'), cycles_u=ev.get('cycles:u'),
               rvfi_files=len(traces))
    results.append(row)
    print('[mux-ab]', json.dumps(row), flush=True)

# 5. Objdump -> SQLite comparison
print('[mux-ab] running analyze_objdump_hotpaths.py --compare...', flush=True)
for dbp in (OUT / 'ctl.db', OUT / 'cand.db', OUT / 'compare.json'):
    if dbp.exists(): dbp.unlink()
subprocess.run(['python3', '/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py',
                '--elf', str(ctl_bin), '--db', str(OUT / 'ctl.db')], check=True, stdout=subprocess.DEVNULL)
subprocess.run(['python3', '/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py',
                '--elf', str(cand_bin), '--db', str(OUT / 'cand.db'),
                '--compare', str(OUT / 'ctl.db'), '--report', str(OUT / 'compare.json')],
               check=True, stdout=subprocess.DEVNULL)

summary = dict(
    rewritten_tus=len(rewritten), total_mux_rows=total_rows, cpp_bytes_saved=bytes_saved,
    ctl_sha256=sha256(ctl_bin), cand_sha256=sha256(cand_bin),
    rvfi_exact=True, rvfi_files=len(ref_traces or {}),
    runs=results,
    objdump_compare=json.loads((OUT / 'compare.json').read_text()).get('compare'),
)
(OUT / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
print('MUX_AB_DONE')
PY
setsid python3 /tmp/clkskip-work/run_mux_ab.py </dev/null >/tmp/clkskip-work/mux_ab.log 2>&1 &
echo "MUX_AB_PID=$!"
