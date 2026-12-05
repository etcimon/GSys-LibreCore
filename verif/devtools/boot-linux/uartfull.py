import re
data=open('/opt/testharness/runs/hyp8-bootwitness-deep100m/output/run-hyp8.log','rb').read()
# pattern: [uart] X where X is any byte including newline (the log line structure: '[uart] ' followed by raw byte)
out=[]
for m in re.finditer(rb'\[uart\] (.)', data, re.DOTALL):
    out.append(m.group(1))
print('total uart write events:', len(out))
s=b''.join(out)
print('--- full output:')
print(s.decode(errors='replace'))
print('--- end')
