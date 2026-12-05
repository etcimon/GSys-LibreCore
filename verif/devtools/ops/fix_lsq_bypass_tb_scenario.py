from pathlib import Path
p=Path('/mnt/e/cva6/verif/tb/core/tb_g6lc_lsq_bypass.sv')
s=p.read_text()
old='''    // ---- scenario F: commit-dropped owner (sb_live low) must become the
    // same sticky dead-owner mark as the transient cancelled mask. This is
    // the cancellation window zicclsm relies on when a split beat is dropped
    // without a completion.
    push(STORE, 6'd40);
'''
new='''    // ---- scenario F: commit-dropped owner (sb_live low) must become the
    // same sticky dead-owner mark as the transient cancelled mask. This is
    // the cancellation window zicclsm relies on when a split beat is dropped
    // without a completion. Flush first so the head is unambiguous.
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
    push(STORE, 6'd40);
'''
assert old in s
s=s.replace(old,new,1)
old='''    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    sb_live_i = '1;
    @(posedge clk_i); #1;
'''
new='''    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    sb_live_i = '1;
    flush_i = 1; @(posedge clk_i); #1; flush_i = 0;
    @(posedge clk_i); #1;
'''
assert old in s
s=s.replace(old,new,1)
p.write_text(s)
print('patched scenario')
