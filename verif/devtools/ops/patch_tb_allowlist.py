import sys
p = "/opt/testharness/runs/hyp8-ptwtrace-aggregate-t1/output/source/verif/regress/remote/hyp8/hyp8_tb.cpp"
s = open(p).read()
old = '    "tlb_trace",\n    nullptr};'
new = '    "tlb_trace",\n    "ptw_rd_trace",\n    nullptr};'
if '"ptw_rd_trace"' in s:
    print("already patched")
    sys.exit(0)
assert old in s, "anchor not found"
open(p, "w").write(s.replace(old, new, 1))
print("patched OK")
