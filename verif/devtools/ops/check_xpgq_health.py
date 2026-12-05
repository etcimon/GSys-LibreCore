import os, time
log='/opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l2_write_read.log'
print('mtime_age', time.time()-os.path.getmtime(log), 'size', os.path.getsize(log))
os.system("ps -o pid,etime,pcpu,pmem,stat,cmd -p 1691668 2>/dev/null")
os.system("pgrep -af 'mc-directed-l3pf4xpgq|hyp8-witness-l3pf4xpgqr' | head -8")
print('last cycprog')
os.system("grep cycprog /opt/testharness/runs/mc-directed-l3pf4xpgq-t1/output/mc_l2_write_read.log 2>/dev/null | tail -4")
print('objcount')
os.system("find /opt/testharness/runs/hyp8-witness-l3pf4xpgqr/output/model -name '*.o' 2>/dev/null | wc -l")
