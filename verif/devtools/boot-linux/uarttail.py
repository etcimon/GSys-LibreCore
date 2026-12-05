import re
data=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read()
# positions of all uart write events
events=[(m.start(),m.group(1)) for m in re.finditer(rb'\[uart\] (.)', data, re.DOTALL)]
print('total events', len(events))
print('--- last 12 write events: byte hex + approx position fraction')
n=len(data)
for pos,b in events[-12:]:
    print('pos%%=%.3f byte=0x%02x %r' % (pos/n, b[0], b))
# also check for uart axi writes (w) in the tail
tail=data[-50000:]
wr=re.findall(rb'\[uart-axi-w\][^\n]*', tail)
print('axi-w lines in last 50k of log:', len(wr))
for w in wr[-4:]: print(w[:100])
rd=re.findall(rb'\[uart-axi-ar\][^\n]*|\[uart-axi-r\][^\n]*', tail)
print('axi read lines in last 50k:', len(rd))
