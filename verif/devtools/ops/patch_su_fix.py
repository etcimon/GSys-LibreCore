import sys
f=sys.argv[1]
s=open(f).read()
old='(lsu_ctrl_i.is_speculative_load_miss || cancelled_mask_i[lsu_ctrl_i.trans_id]);'
new='(lsu_ctrl_i.is_speculative_load_miss || cancelled_mask_i[lsu_ctrl_i.trans_id] ||\n                         !sb_live_i[lsu_ctrl_i.trans_id]);'
assert s.count(old)==1, f'count={s.count(old)}'
open(f,'w').write(s.replace(old,new))
print('PATCHED')
