from pathlib import Path
pairs = [
 Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/lsu_bypass.sv'),
 Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_store_unit.sv'),
]
for p in pairs:
    b=p.read_bytes()
    print(p.name, 'before', len(b), 'crlf', b.count(b'\r\n'))

p=pairs[0]
s=p.read_bytes().decode('utf-8')
old='''    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,\r\n'''
new='''    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] cancelled_mask_i,\r\n    // Scoreboard issued mask. cancelled_mask_i is transient across the\r\n    // commit-drop boundary; an entry already posted into this queue can\r\n    // outlive that window. Treat loss of scoreboard liveness as the same\r\n    // dead-owner evidence and make the bypass sticky mark cover it.\r\n    input logic [G6LCCfg.NR_SB_ENTRIES-1:0] sb_live_i,\r\n'''
assert old in s
s=s.replace(old,new,1)
repls=[
('''                  cancelled_mask_i[req_wr.trans_id]\r\n''','''                  (cancelled_mask_i[req_wr.trans_id] || !sb_live_i[req_wr.trans_id])\r\n'''),
('''                  cancelled_mask_i[mem_q[s].trans_id]);\r\n''','''                  (cancelled_mask_i[mem_q[s].trans_id] || !sb_live_i[mem_q[s].trans_id]));\r\n'''),
('''          cancelled_mask_i[mem_n[s].trans_id])\r\n''','''          (cancelled_mask_i[mem_n[s].trans_id] || !sb_live_i[mem_n[s].trans_id]))\r\n'''),
('''        cancelled_mask_i[lsu_ctrl_o.trans_id])\r\n''','''        (cancelled_mask_i[lsu_ctrl_o.trans_id] || !sb_live_i[lsu_ctrl_o.trans_id]))\r\n'''),
('''                cancelled_mask_i[mem_q[i].trans_id])\r\n''','''                (cancelled_mask_i[mem_q[i].trans_id] || !sb_live_i[mem_q[i].trans_id]))\r\n'''),
('''            cancelled_mask_i[ref_n.trans_id])\r\n''','''            (cancelled_mask_i[ref_n.trans_id] || !sb_live_i[ref_n.trans_id]))\r\n'''),
]
for old,new in repls:
    if old not in s:
        print('missing pattern',old[:80])
        raise SystemExit(1)
    s=s.replace(old,new,1)
p.write_bytes(s.encode('utf-8'))

p=pairs[1]
s=p.read_bytes().decode('utf-8')
old='''      .cancelled_mask_i,\r\n      .flush_i,\r\n'''
new='''      .cancelled_mask_i,\r\n      .sb_live_i,\r\n      .flush_i,\r\n'''
assert old in s
s=s.replace(old,new,1)
p.write_bytes(s.encode('utf-8'))

for p in pairs:
    b=p.read_bytes()
    print(p.name, 'after', len(b), 'crlf', b.count(b'\r\n'))
