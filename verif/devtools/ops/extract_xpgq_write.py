import os
log='/opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l2_write_read.log'
for pat in ['mc_cache','stall_census','mc_verdict','smt_stats']:
 print('---',pat)
 os.system("grep '%s' %s 2>/dev/null | tail -4"%(pat,log))
