import json
b = json.loads(open('.devin-tmp/svt-hyp8-board-before.json').read())
a = json.loads(open('.devin-tmp/svt-12final-after.json').read())
mods = [
    'stb_insert', 'bht', 'g6lc_ptw_leg_decode', 'g6lc_iq', 'g6lc_shared_tlb',
    'instr_realign', 'g6lc_fe_override', 'g6lc_fe_redirect', 'perf_counters',
    'g6lc_flu_reserve', 'g6lc_rrip_repl', 'g6lc_rob',
]
bm = {m: max(p['total_fo4'] for p in b['paths'] if p['startpoint'].split('.')[0] == m) for m in mods}
am = {m: max(p['total_fo4'] for p in a['paths'] if p['startpoint'].split('.')[0] == m) for m in mods}
tot = 0.0
wins = 0
for i, m in enumerate(mods, 1):
    d = am[m] - bm[m]
    tot += d
    if d < 0:
        wins += 1
    print(f'{i:2d}. {m:22s} {bm[m]:6.2f} -> {am[m]:6.2f} FO4  ({d:+7.2f})')
print(f'IMPROVED={wins}/{len(mods)}  TOTAL_DELTA={tot:+.2f} FO4')
