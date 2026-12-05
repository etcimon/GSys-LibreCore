from pathlib import Path
p=Path('/mnt/e/cva6/build-platform/workspace/hyp/hyp_redesign_core_8fo4/analysis/implementation-log.md')
b=p.read_bytes()
bad=b'- ** r68 checkpoint pass**:  completed its 43M-cycle budget with no , , assertion, oops, or panic; it retired 10,371,296 instructions and reached the normal cycle-cap success path. The untraced  witness independently passed the deterministic lbypkill r68 epoch at cycle 42,560,218 and continued cleanly past 48.6M cycles (no r68/oops/panic/assertion). This validates the persistent dead-owner kill mask for the r68 blocker. The next decisive epoch is the former LSU/zicclsm freeze window around 55.85M cycles.'
good=b'- **`iqkill` r68 checkpoint pass**: `hyp8-bootwitness-iqkill-flowtrace` completed its 43M-cycle budget with no `g6lc_r68_iqleg_head_only`, `%Error`, assertion, oops, or panic; it retired 10,371,296 instructions and reached the normal cycle-cap success path. The untraced `hyp8-bootwitness-iqkill-1cpu` witness independently passed the deterministic lbypkill r68 epoch at cycle 42,560,218 and continued cleanly past 48.6M cycles (no r68/oops/panic/assertion). This validates the persistent dead-owner kill mask for the r68 blocker. The next decisive epoch is the former LSU/zicclsm freeze window around 55.85M cycles.'
if bad not in b:
    print('bad line not found')
else:
    p.write_bytes(b.replace(bad,good,1))
    print('fixed')
