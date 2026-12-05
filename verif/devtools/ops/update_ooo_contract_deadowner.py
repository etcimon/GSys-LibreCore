from pathlib import Path
p=Path('core/ooo/AGENTS-ooo-contract.md')
s=p.read_text()
needle="""LSU pre-grant entries use scoreboard liveness as a second kill witness: `cancelled_mask` names the
wrong-path slot only while that slot is live, whereas a commit-dropped memory operation can still arrive
in `lsu_bypass` afterwards. `lsu_bypass` therefore treats `!sb_live_i[tid]` as dead-owner evidence and
sticky-marks the queued/output entry so split and response-awairing consumers can release it; correct
LSU issue is downstream of scoreboard allocation, so absence of liveness is not a new-allocation alias.
"""
insert=needle+"""
The flat canonical IQ deliberately does **not** use `!sb_live_i` as a second kill input. Its per-slot
cancel verdict is recomputed every cycle while the scoreboard cancellation mask is level-held through
the commit-drop edge, so the verdict is already latched before liveness can fall; unlike the hyp8
banked IQ it has no held bank/arbitration record that can survive afterwards. `sb_live_i` therefore
remains assertion-only in `core/ooo/g6lc_iq.sv`. If a pipelined arbiter, faster reclaim, or trans_id
epoch reuse is added to the canonical flat queue, this exclusion must be revisited with a realistic
cancellation/commit-drop leaf.
"""
if insert not in s:
    if needle not in s: raise SystemExit('anchor missing')
    s=s.replace(needle,insert,1)
p.write_text(s)
