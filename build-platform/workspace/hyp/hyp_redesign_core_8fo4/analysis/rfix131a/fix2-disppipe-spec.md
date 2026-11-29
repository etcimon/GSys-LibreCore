# Fix #2 implementation spec — pipelined dispatch-group capture (disppipe)

Status: DESIGN COMPLETE, implementation not started. Target: compressed streams
1.295 -> up to 2.0 instr/cy (fetch floor); removes the 6cy/group serialization
(capture 1 + pend 4 + grpv 1) that caps dispatch at 1.333 instr/cy for 8-wide groups.

## 1. Why the serial design cannot overlap (verified facts)

- `sb_lifecycle.sv:255-260`: presentation is combinational fall-through of the decode
  input: `issue_instr_valid_o = decoded_instr_valid_i & issue_open`;
  `decoded_instr_ack_o = issue_ack_i & issue_open` — the decode side pops ONLY at the
  alloc-ack edge. `alloc_fire = decoded_instr_valid_i && decoded_instr_ack_o` writes
  slots from the SAME live input at the same edge.
- `g6lc_ooo_dispatch.sv`: `can_go = ... && !grp_pend_q && !(|grp_v_q)` — a new capture is
  blocked while a group occupies the rename pipe (grp_pend_q, 4cy) or awaits alloc
  (grp_v_q, 1cy). Capture of a second group would re-read the SAME unpopped presentation
  -> double capture. Proven: no cheap overlap variant is sound.
- The rename pipe itself already supports 3 groups in flight (`g6lc_rename.sv`
  `can_capture = !(r1_v_q && (RRS==1 || res_vld) && s2_v_q)`), resolves inter-group deps
  via prev0/prev1, and `ren_stall` already reaches `can_go`. The serialization is purely
  the wrapper contract.
- memdep (`g6lc_memdep.sv`): query registered, verdict out 1cy later, back-to-back
  queries fine — verdicts emerge in capture order at capture+1.
- mem_q slot records never carry rename tags (`ooo_renamed` stays 0 in lifecycle; phys
  tags live in dispatch/IQ/ROB only) — the alloc record is purely the architectural sbe.

## 2. Architecture

Three ordered positions per group: CAPTURE (pipe entry) -> PUBLISH (pipe exit, +4cy)
-> ALLOC (grp_go/ack). Order is identical at all three (strictly in-order pipe).

### 2.1 capture-pop seam (sb_lifecycle)
- New input `capture_pop_i[NP-1:0]` (per-lane, prefix-shaped). Effect: pops decode lanes
  WITHOUT allocating: `decoded_instr_ack_o[i] = (issue_ack_i[i] | capture_pop_i[i]) & issue_open[i]`.
  alloc_fire must remain alloc-only: `alloc_fire[i] = decoded_instr_valid_i[i] && issue_ack_i[i] && issue_open[i] && keep`
  — i.e. decoded_instr_ack_o can no longer be the alloc term; split the two.
- trans_id assignment unchanged: ids `issue_pointer[i]` = base+lane computed AT ALLOC
  exactly as today. Valid because alloc order == program order. issue_pointer,
  commit/reclaim window accounting, wdist: UNTOUCHED (no capture-time advance, no gaps).
- Alloc data override: new inputs `alloc_valid_i[NP]`, `alloc_sbe_i[NP]` (and
  `alloc_link`-relevant fields ride in sbe). When `G6LC_HYP8_DISPPIPE` is defined,
  `a_sbe`/`alloc_fire` valid source reads these instead of `decoded_instr_i`/
  `decoded_instr_valid_i`. Default path byte-identical when the define is off.

### 2.2 capture FIFO (g6lc_ooo_dispatch, new)
Depth 8 entries x NP lanes; entries written at capture, read at publish, freed at alloc.
Three monotonic pointers (wrap): `cf_wr` (capture), `cf_pub` (publish), `cf_alloc` (free).
Stored per lane: `dispatch_sbe_i` (full arch sbe), `dispatch_orig_i`, capture-time valid
prefix bit. Per group: may_bypass verdicts captured at capture+1 from md_predict_v
(second small side-array write at capture+1, in capture order), `steer` if needed.
NOT stored: trans_id (alloc-time computed), phys tags (pipe-delivered at publish).

### 2.3 publish path changes
- `sbe_pub[p]` base reads FIFO[cf_pub] instead of `dispatch_sbe_i`; phys tags from pipe
  as today. `ooo_renamed`/zombie masking replaced by the frozen capture-time valid prefix
  (the whole `dispatch_valid_pub_i` re-read machinery becomes dead for the pipelined path —
  zombie lanes are impossible under capture-time freeze).
- grp_v_q single entry -> published-group FIFO depth 2-4 (pg_fifo): entries = the current
  grp_*_q record set. grp_go/ack operate on pg_fifo head; publish writes pg_fifo tail.
  Overflow impossible by credit construction (2.4).
- alloc-ack edge: present pg_fifo-head arch sbe lanes as `alloc_sbe_i` to lifecycle;
  lane-valid as `alloc_valid_i`; dispatch computes grp_tid = issue_pointer_q + lane
  (needs issue_pointer_q plumbed into dispatch — check existing outputs; lifecycle
  already exposes issue_pointer_q_o).

### 2.4 credit flow control
- Credits: in-flight = captures - publishes (pipe occupancy counter, inc at capture,
  dec at publish); unallocated = publishes - allocs (inc at publish, dec at alloc-ack).
  can_go requires in-flight + unallocated < CAP. With pipe latency 4 and alloc typically
  1cy, CAP = 5 allows full overlap; pg_fifo depth covers max unallocated (start 4).
  Tune by measurement.
- Decode-side backpressure is automatic: unpopped decode lanes simply wait (same as today).

### 2.5 kill/flush drain (the correctness-critical part)
mispredict_i/flush_i/flush_unissued_i must atomically clear: rename pipe (kill_all —
exists), capture FIFO (all three pointers reset to equal), pg_fifo, grp bookkeeping.
No rewind needed: flushed groups are dead (frontend re-fetches; decode side flushed on
the same events). Verify per event:
- flush_unissued between capture and alloc: today the zombie re-read masks dead lanes;
  under freeze, the captured group would still allocate!! CRITICAL: check whether
  flush_unissued can legitimately hit a group whose lanes are partially correct-path.
  In-order capture implies pipe groups are younger than any flushing instruction, so
  full-kill is correct IF the flush source is older. Verify flush_unissued semantics
  (it kills everything unissued — includes all in-flight dispatch groups by construction).
  The one exception pattern today: quiesce (SMT) — quiesced lanes are NOT dead, just
  masked. rfix131a-46 exists precisely because quiesce must not kill in-flight groups.
  Under pipelining: quiesce gates new captures only (same as today); in-flight groups
  proceed — matches current pub semantics. MUST revalidate smt witnesses.
- Partially-acknowledged groups: alloc-ack is all-or-nothing per group (grp_done) —
  no partial state survives across cycles; kill edges are clean.

### 2.6 memdep/csr/ckpt ordering checklist
- memdep: query at capture (as today), verdict captured into cf side-array at capture+1.
- CSR credit ordering: grp_csr_need predecode moves into pg_fifo entries (same logic,
  per-entry). csr_credit_i accounting order unchanged (alloc order).
- ckpt: rename pipe internal, already multi-group safe.
- lsq_disp_block (capture-side need_ld/need_st from LIVE input) stays; lsq_grp_block
  reads pg_fifo head counts.

## 3. Implementation order (each step compilable, ifdef-guarded)

Guard: `G6LC_HYP8_DISPPIPE`. Default netlist byte-identical throughout; promote only
after full witness validation.
1. lifecycle: capture_pop_i + alloc override inputs (default tied off in issue_stage).
2. dispatch: capture FIFO write/read + pg_fifo replacing grp_v_q; publish reads FIFO;
   serial can_go unchanged -> validate bit-similar behavior (small timing deltas from
   earlier decode pops acceptable; functional equality required).
3. credit gate relaxation -> pipelined operation. Measure group cadence on leaf/directed.
4. Kill-drain audit + zombie machinery removal for the pipelined path.
5. Leaf test: tb driving the dispatch wrapper with synthetic groups, measure cy/group
   (target ~2cy/group sustained vs 6cy baseline) + correctness oracles
   (in-order alloc, no double-alloc, kill recovery).
6. Witness: mc_nopstream2 (expect 1.295 -> toward 2.0), nopstream4 (unchanged ~0.95),
   full regressions, sv-timing on g6lc_ooo_dispatch + sb_lifecycle.

## 4. Risks / open verifications
- flush_unissued exact semantics vs in-flight frozen groups (2.5) — READ the flush
  generation logic before step 4.
- SMT/quiesce interplay (rfix131a-46) — needs mc smt witness.
- memdep multi-group: verify NR_QUERY width vs NP lanes per capture (single-cycle
  multi-lane query is the current behavior — unchanged; back-to-back capture queries
  pipeline through the registered input — verify no enable/stall feedback into capture).
- issue_open narrowing: capture_pop must respect issue_open exactly as ack does today
  (capacity check is per-lane; capture of a group needs lane-count free slots — the
  existing rob_full/iq_full/free-count gates in can_go cover, verify).
- Area cost: capture FIFO 8 x 8 lanes x sbe(~150b?) is large; consider depth 4 first.
  sv-timing check on the FIFO read mux into publish path.
