d=open('/opt/testharness/runs/hyp8-bootwitness-xl10b/output/run-hyp8.log',errors='replace').read().splitlines()
# print two full heartbeat lines (with cyc=)
hb=[l for l in d if 'cyc=' in l]
print('heartbeat count:', len(hb))
print('FIRST:', hb[0][:600])
print()
print('LAST:', hb[-1][:600])
