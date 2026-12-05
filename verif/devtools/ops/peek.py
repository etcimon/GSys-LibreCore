import os
paths = [
 "/opt/testharness/runs/mc-smt-both-t2/output/mc_smt_sibling_both_present.log",
 "/opt/testharness/runs/mc-smtstats-t1/output/mc_all_harts_present.log",
]
for p in paths:
    print("=====", p)
    if os.path.exists(p):
        d = open(p, errors='replace').read()
        print("LEN", len(d))
        print(d[-6000:])
    else:
        print("NOFILE")
