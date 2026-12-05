import subprocess
from pathlib import Path
from difflib import SequenceMatcher

f = 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/rfix131a/worklog.md'
head = subprocess.check_output(['git', 'show', 'HEAD:' + f]).splitlines(keepends=True)
cur = Path(f).read_bytes().splitlines(keepends=True)

def norm(b):
    return b.rstrip(b'\r\n')

hn = [norm(x) for x in head]
cn = [norm(x) for x in cur]
sm = SequenceMatcher(None, hn, cn, autojunk=False)
out = []

def lend_head(i):
    if 0 <= i < len(head) and head[i].endswith(b'\r\n'):
        return b'\r\n'
    if 0 <= i < len(head) and head[i].endswith(b'\n'):
        return b'\n'
    return b'\r\n'

for tag, i1, i2, j1, j2 in sm.get_opcodes():
    if tag == 'equal':
        out.extend(head[i1:i2])
    else:
        lend = lend_head(i1) if i1 < len(head) else (lend_head(i1 - 1) if i1 else b'\r\n')
        for line in cur[j1:j2]:
            out.append(norm(line) + lend)

Path(f).write_bytes(b''.join(out))
print('reconstructed worklog endings, opcodes', len(sm.get_opcodes()))
