from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/load_unit.sv')
b=p.read_bytes()
old=b'''  always_comb begin : ldbuf_comb
    //  Free read entry (in the case of fall-through mode, free the entry
    //  only if there is no pending load). hyp8: freeing happens at L5
    //  publish or tombstone/rkill drain, not at the rvalid pulse.
    //  r127: cleared through the one-hot pop mask (an AND per slot) instead
    //  of an indexed write behind the pop-index mux; same next state.
    ldbuf_valid_d = ldbuf_valid_q &
        ~(ldbuf_pop_oh & {G6LCCfg.NrLoadBufEntries{!LDBUF_FALLTHROUGH || !ldbuf_w}});
    //  Track a new outstanding operation in the load buffer
    if (ldbuf_w) begin
      ldbuf_valid_d[ldbuf_windex] = 1'b1;
    end
  end
'''
new=b'''  always_comb begin : ldbuf_comb
    //  Free read entry (in the case of fall-through mode, free the entry
    //  only if there is no pending load). hyp8: freeing happens at L5
    //  publish or tombstone/rkill drain, not at the rvalid pulse.
    //  r127: cleared through the one-hot pop mask (an AND per slot) instead
    //  of an indexed write behind the pop-index mux; same next state.
    ldbuf_valid_d = ldbuf_valid_q &
        ~(ldbuf_pop_oh & {G6LCCfg.NrLoadBufEntries{!LDBUF_FALLTHROUGH || !ldbuf_w}});
    //  A scoreboard trans_id has only one architectural lifetime. If a new
    //  load is granted while an older slot still carries the same trans_id,
    //  the older slot is necessarily a stale duplicate/replay leftover; its
    //  response must not be able to publish into the new lifetime. Drop the
    //  stale slot immediately rather than waiting for a response that a
    //  killed cache request may never return. The just-granted slot is
    //  excluded so same-cycle replacement still allocates normally.
    for (int unsigned li = 0; li < G6LCCfg.NrLoadBufEntries; li++) begin
      if (ldbuf_w && (ldbuf_id_t'(li) != ldbuf_windex) && ldbuf_valid_q[li] &&
          (ldbuf_q[li].trans_id == ldbuf_wdata.trans_id))
        ldbuf_valid_d[li] = 1'b0;
    end
    //  Track a new outstanding operation in the load buffer
    if (ldbuf_w) begin
      ldbuf_valid_d[ldbuf_windex] = 1'b1;
    end
  end
'''
if old not in b:
 print('pattern-missing')
 raise SystemExit(1)
p.write_bytes(b.replace(old,new,1))
print('patched')
