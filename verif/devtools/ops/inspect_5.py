import json
a = json.loads(open('.devin-tmp/svt-10mods-after.json').read())
for m in ['instr_queue', 'g6lc_ptw_leg_decode', 'g6lc_freelist', 'g6lc_fe_override', 'g6lc_bp_ckpt']:
    print('===', m, '===')
    ps = sorted([x for x in a['paths'] if x['startpoint'].split('.')[0] == m], key=lambda x: -x['total_fo4'])
    for p in ps[:3]:
        loc = (p.get('primary_loc') or {})
        print(f"  {p['total_fo4']:5.2f} FO4  nodes={p['node_count']:3d}  {p['startpoint']} -> {p['endpoint']}  line={loc.get('start_line')}")
