python3 - <<'PY'
import glob, re
from collections import Counter
M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'
for f in sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_he3e5f5a1__*.cpp')):
    if '__Slow' in f: continue
    t = open(f).read()
    for fn in ('__Vthread__nba__0', '__Vthread__nba__1', '_eval_act', '_eval_ico'):
        m = re.search(rf'void Vg6lc_testharness___024root_+{fn.lstrip("_")}\(.*?^\}}', t, re.S|re.M)
        if not m or len(m.group(0)) < 500: continue
        body = m.group(0)
        guard_stack = []
        in_if = False
        if_buf = []
        stats = Counter()
        global_examples = Counter()
        for line in body.splitlines()[1:-1]:
            s = line.strip()
            if in_if:
                if_buf.append(s)
                if s.endswith('{'):
                    g = ' '.join(if_buf)[:-1].strip()
                    guard_stack.append(g)
                    in_if = False
                    if_buf = []
                continue
            if s.startswith('if ('):
                if s.endswith('{'):
                    guard_stack.append(s[:-1].strip())
                else:
                    in_if = True
                    if_buf = [s]
                continue
            if s == '}':
                if guard_stack: guard_stack.pop()
                continue
            cm = re.search(r'(Vg6lc_testharness_g6lc_core\S+?)\(\(&vlSymsp->TOP__g6lc_testharness__i_cluster__gen_core__BRA__(\d)__KET__', s)
            if cm:
                kind = 'comb' if '_comb__' in cm.group(1) else ('ico' if '_ico_' in cm.group(1) else 'seq')
                g = guard_stack[-1] if guard_stack else 'UNGUARDED'
                core = int(cm.group(2))
                # Trigger indices:
                # 0x0 = posedge clk_i (word 0 bit 0 = 0x1)
                # 0x447 = posedge clk_i or negedge rst_ni (word 0x11 bit 7 = 0x80)
                # 0x44b = negedge ndmreset_n or posedge clk_i (word 0x11 bit 11 = 0x800)
                # 0x44e,0x44f,0x456 = core 0 (word 0x11 bits 14,15,22 = 0x40c000)
                # 0x450,0x451,0x457 = core 1 (word 0x11 bits 16,17,23 = 0x830000)
                # 0x452,0x453,0x458 = core 2 (word 0x11 bits 18,19,24 = 0x10c0000)
                # 0x454,0x455,0x459 = core 3 (word 0x11 bits 20,21,25 = 0x2300000)
                global_clk = False
                if any(x in g for x in ('at(0U)', 'at(0x447U)', 'at(0x44bU)')):
                    global_clk = True
                for wm in re.finditer(r'wordAny\((0x[0-9a-f]+|\d+)U,\s*(0x[0-9a-f]+|\d+)ULL\)', g):
                    w = int(wm.group(1), 0)
                    mask = int(wm.group(2), 0)
                    if (w == 0 and (mask & 1)) or (w == 0x11 and (mask & ((1<<7)|(1<<11)))):
                        global_clk = True
                if g == 'UNGUARDED': cls = 'UNGUARDED'
                elif global_clk:
                    cls = 'FIRED_BY_GLOBAL_CLK_I'
                    if core == 1: global_examples[g[:120]] += 1
                else:
                    cls = 'SKIPPED_WHEN_CORE_SLEEPS'
                stats[(kind, core, cls)] += 1
        print(f'=== {fn} ===')
        for k, v in sorted(stats.items()):
            print(f'  core{k[1]} {k[0]:4s} {k[2]:28s}: {v}')
        if global_examples:
            print('  top core1 global-clk guards:')
            for g, c in global_examples.most_common(6):
                print(f'    {c:4d}x {g}')
PY
echo "=== BUILD STATUS ==="
for t in hyp8-sleepgatefix-aggregate-t1 hyp8-mc-csrfix-aggregate-t1 hyp8-storamic-csrfix-aggregate-t1; do
  echo "--- $t ---"
  tail -n 3 /opt/testharness/runs/$t/output/driver.log 2>/dev/null || true
done
