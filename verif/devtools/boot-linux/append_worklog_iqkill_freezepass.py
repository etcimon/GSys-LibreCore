from pathlib import Path
p=Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/implementation-log.md')
b=p.read_bytes()
entry=b'- **`iqkill` former-freeze checkpoint pass**: the untraced lean-DT boot witness passed the former sfencefix hard-freeze epoch. At cycle 57,300,000 it had retired 13,917,704 instructions with no r68, oops, panic, `%Error`, or assertion, versus the prior durable freeze at approximately cycle 55.85M and retired count 13,480,881. This is the first end-to-end evidence that the combined `lbypkill` LSU dead-owner consumption rule and `iqkill` persistent issue-queue dead-owner kill mask close both lifetime holes. Kernel UART is still at the memory-availability line, so full OpenWrt boot remains open; the 160M-cycle long witness is behind the primary as an independent reproduction.\n\n'
marker=b'**`iqkill` former-freeze checkpoint pass**'
if marker not in b:
    if not b.endswith(b'\n'):
        b += b'\n'
    p.write_bytes(b+entry)
    print('appended')
else:
    print('already present')
