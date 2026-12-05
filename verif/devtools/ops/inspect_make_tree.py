import os
os.system("ps -eo pid,ppid,etime,pcpu,stat,args | grep -E 'hyp8-witness-l3pf4xpgqr|Vg6lc_testharness.mk' | grep -v grep | head -12")
