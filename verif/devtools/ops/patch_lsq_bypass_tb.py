from pathlib import Path
p=Path('/mnt/e/cva6/verif/tb/core/tb_g6lc_lsq_bypass.sv')
s=p.read_text()
old='''  logic [CFG.NR_SB_ENTRIES-1:0] cancelled_mask_i;
'''
new='''  logic [CFG.NR_SB_ENTRIES-1:0] cancelled_mask_i;
  logic [CFG.NR_SB_ENTRIES-1:0] sb_live_i;
'''
assert old in s
s=s.replace(old,new,1)
old='''    rst_ni = 0; flush_i = 0; cancelled_mask_i = '0; resolved_branch_i = '0;
'''
new='''    rst_ni = 0; flush_i = 0; cancelled_mask_i = '0; sb_live_i = '1; resolved_branch_i = '0;
'''
assert old in s
s=s.replace(old,new,1)
old='''    #20;
    if (saw_desync) begin
'''
new='''    // ---- scenario F: commit-dropped owner (sb_live low) must become the
    // same sticky dead-owner mark as the transient cancelled mask. This is
    // the cancellation window zicclsm relies on when a split beat is dropped
    // without a completion.
    push(STORE, 6'd40);
    @(posedge clk_i); #1; idle();
    if (!lsu_ctrl_o.valid || lsu_ctrl_o.trans_id !== 6'd40)
      $display("[byp-cancel] setup head missing v=%b tid=%0d", lsu_ctrl_o.valid, lsu_ctrl_o.trans_id);
    sb_live_i[40] = 1'b0;
    @(posedge clk_i); #1;
    if (!lsu_ctrl_o.is_speculative_load_miss) begin
      $display("FAIL tb_g6lc_lsq_bypass sb_live cancel was not sticky-marked");
      saw_desync = 1;
    end else begin
      $display("[byp-cancel] sb_live-low head sticky-marked tid=%0d", lsu_ctrl_o.trans_id);
    end
    pop_st_i = 1; @(posedge clk_i); #1; pop_st_i = 0;
    sb_live_i = '1;
    @(posedge clk_i); #1;

    #20;
    if (saw_desync) begin
'''
assert old in s
s=s.replace(old,new,1)
p.write_text(s)
print('patched',p)
