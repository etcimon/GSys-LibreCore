import re
from pathlib import Path
p = Path('verif/regress/remote/hyp8/tracedb/ingest.py')
s = p.read_text(encoding='utf-8')

# 1. etypes
a = "    'verdict': ('verdict', '', 'harness end-of-test line'),\n"
assert a in s
s = s.replace(a, a +
"    'stall.l2': ('liveness', '', '+smt_stats L2 FSM/MSHR state older than the stall gap, or live at final'),\n"
"    'stall.l3': ('liveness', '', '+smt_stats L3-as-L2 FSM/MSHR state older than the stall gap, or live at final'),\n"
"    'stall.coh': ('liveness', '', '+smt_stats coherence-hub AR/AW slot or invalidation live past the gap / at final'),\n"
"    'stall.xbar': ('liveness', '', 'xbar demux AR/AW offered and refused (id counter full / foreign select / slave)'),\n"
"    'stall.dcache': ('liveness', '', 'L1 D-cache read requests pending with no grant'),\n", 1)

# 2. stall records
a = "            elif s.startswith('[seq-gap]'):\n"
assert a in s
s = s.replace(a,
"            elif s.startswith(('[l2-stall]', '[coh-stall]', '[xbar-ar-stall]', '[xbar-aw-stall]',\n"
"                               '[dcache-stall]')):\n"
"                kv = dict(RE_KV.findall(s))\n"
"                if 'cyc' in kv and kv['cyc'].isdigit():\n"
"                    run.cycle = int(kv['cyc'])\n"
"                tag_ = s[1:s.index(']')]\n"
"                why = s.split()[1] if tag_ in ('l2-stall', 'coh-stall') else ''\n"
"                if tag_ == 'l2-stall':\n"
"                    et = 'stall.l3' if 'i_l3' in s else 'stall.l2'\n"
"                    et += '.mshr' if ' mshr[' in s else '.fsm'\n"
"                elif tag_ == 'coh-stall':\n"
"                    mslot = re.search(r' (ar|aw|inv)\[\d+\]', s)\n"
"                    et = 'stall.coh.' + (mslot.group(1) if mslot else 'hub')\n"
"                elif tag_ == 'dcache-stall':\n"
"                    et = 'stall.dcache'\n"
"                else:\n"
"                    ch = tag_.split('-')[1]\n"
"                    blk = ('full' if kv.get('full') == '1' else\n"
"                           'selocc' if (kv.get('selocc') == '1' and\n"
"                                        kv.get('lkupsel') != kv.get(ch + 'sel')) else\n"
"                           'slave' if kv.get(ch) == '0' else 'other')\n"
"                    et = f'stall.xbar.{ch}.{blk}'\n"
"                line_ = kv.get('line') or kv.get('addr')\n"
"                run.ev('stall', et, core=core_of(s), addr=hx(line_) if line_ else None,\n"
"                       aux=why or None, detail=kv, raw=s)\n" + a, 1)

# 3. SIGTERM verdict
a = "            elif line.startswith(b'[uart] ') and b'uart_bytes=' not in line:\n"
assert a in s
s = s.replace(a,
"            elif '*** TERMINATED (SIGTERM) ***' in s:\n"
"                mv = re.search(r'after (\d+) cycles', s)\n"
"                if mv:\n"
"                    run.cycle = int(mv.group(1))\n"
"                run.verdict = 'stopped'\n"
"                run.ev('verdict', 'verdict.sigterm', aux=run.verdict, raw=s)\n" + a, 1)

# 4. wall-clock kill has no harness line: take the runner's state
a = "    run = Run(tag, test, kind, log, meta)\n    parse_log(run)\n"
assert a in s
s = s.replace(a, a +
"    if run.verdict is None and kind != 'witness':\n"
"        # no harness end-of-test line: a runner wall-clock kill ('timeout') or\n"
"        # a log still being written. Never a pass.\n"
"        run.verdict = {'timeout': 'killed(wall)'}.get(meta.get('state'), 'no-verdict')\n", 1)

# 5. discover
a = """    for name, kind in (('smokes-results.json', 'smoke'), ('probe-results.json', 'probe')):
        if (out / name).is_file():
            res = json.loads((out / name).read_text())
            for test, e in res.get('tests', {}).items():
                log = out / f'{test}.log'
                if log.is_file():
                    found.append((test, kind, log,
                                  {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                                   'argv': e.get('argv'), 'elf': (e.get('argv') or [None])[-1]}))
    return out, found
"""
assert a in s
s = s.replace(a, """    # mc-directed-results.json is written after every test; its
    # smokes-results.json mirror only when the suite ends, so a stopped or
    # still-running suite is discovered through the former.
    seen = set()
    res = {}
    for name, kind in (('smokes-results.json', 'smoke'), ('mc-directed-results.json', 'smoke'),
                       ('probe-results.json', 'probe')):
        if (out / name).is_file():
            res = json.loads((out / name).read_text())
            for test, e in res.get('tests', {}).items():
                log = out / f'{test}.log'
                if log.is_file() and test not in seen:
                    seen.add(test)
                    found.append((test, kind, log,
                                  {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                                   'argv': e.get('argv'), 'elf': (e.get('argv') or [None])[-1],
                                   'state': e.get('state')}))
    # A test in flight when its runner died has a model log and no entry.
    if (out / 'elf').is_dir():
        for elf in sorted((out / 'elf').glob('*.elf')):
            log = out / f'{elf.stem}.log'
            if elf.stem not in seen and log.is_file() and log.stat().st_size:
                seen.add(elf.stem)
                found.append((elf.stem, 'smoke', log,
                              {'intTag': res.get('intTag'), 'modelSha256': res.get('modelSha256'),
                               'elf': str(elf), 'state': 'in-flight'}))
    return out, found
""", 1)
p.write_text(s, encoding='utf-8', newline='\n')
print('patched')
