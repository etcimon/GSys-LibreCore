from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv')
s=p.read_text()
# Counter declarations.
old="""  int unsigned mc_cnt_l3_pf_issue, mc_cnt_l3_pf_useful, mc_cnt_l3_pf_drop;
  int unsigned mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy;"""
new="""  int unsigned mc_cnt_l3_pf_issue, mc_cnt_l3_pf_useful, mc_cnt_l3_pf_drop;
  int unsigned mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy;
  int unsigned mc_cnt_l3_pf_dtag, mc_cnt_l3_pf_dinflt, mc_cnt_l3_pf_dwtrk,
               mc_cnt_l3_pf_dway, mc_cnt_l3_pf_dmshr;"""
assert old in s
s=s.replace(old,new,1)
# Observation declarations.
old="""  logic mc_l3_pf_cand_obs, mc_l3_pf_wait_obs, mc_l3_pf_noport_obs, mc_l3_pf_probebusy_obs;"""
new="""  logic mc_l3_pf_cand_obs, mc_l3_pf_wait_obs, mc_l3_pf_noport_obs, mc_l3_pf_probebusy_obs;
  logic mc_l3_pf_dtag_obs, mc_l3_pf_dinflt_obs, mc_l3_pf_dwtrk_obs,
        mc_l3_pf_dway_obs, mc_l3_pf_dmshr_obs;"""
assert old in s
s=s.replace(old,new,1)
# Hierarchical observation assignments in gen_l3.
old="""    assign mc_l3_pf_probebusy_obs = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld &&
                                    i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_probe_q;"""
new="""    assign mc_l3_pf_probebusy_obs = i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_cand_vld &&
                                    i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_probe_q;
    // One-hot drop-cause census in the same cycle as l3_pf_drop_o. The first
    // three causes are explicit tag/MSHR/write-tracker probe results. If none
    // of them blocks, pf_way_ok isolates way occupancy from the final MSHR
    // reserve/full threshold without needing hierarchical localparam refs.
    assign mc_l3_pf_dtag_obs   = mc_l3_pf_drop_obs &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit;
    assign mc_l3_pf_dinflt_obs = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit;
    assign mc_l3_pf_dwtrk_obs  = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match;
    assign mc_l3_pf_dway_obs   = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_way_ok;
    assign mc_l3_pf_dmshr_obs  = mc_l3_pf_drop_obs &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.tag_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.mshr_lookup_hit &&
                                 !i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.wtrk_line0_match &&
                                 i_cluster.gen_l3.i_l3.i_l3_as_l2.gen_l2.pf_way_ok;"""
assert old in s
s=s.replace(old,new,1)
# nol3 ties.
old="""    assign mc_l3_pf_probebusy_obs = 1'b0;
  end"""
new="""    assign mc_l3_pf_probebusy_obs = 1'b0;
    assign mc_l3_pf_dtag_obs = 1'b0;
    assign mc_l3_pf_dinflt_obs = 1'b0;
    assign mc_l3_pf_dwtrk_obs = 1'b0;
    assign mc_l3_pf_dway_obs = 1'b0;
    assign mc_l3_pf_dmshr_obs = 1'b0;
  end"""
assert old in s
s=s.replace(old,new,1)
# Counting.
old="""      mc_cnt_l3_pf_probebusy <= mc_cnt_l3_pf_probebusy + mc_l3_pf_probebusy_obs;"""
new="""      mc_cnt_l3_pf_probebusy <= mc_cnt_l3_pf_probebusy + mc_l3_pf_probebusy_obs;
      mc_cnt_l3_pf_dtag <= mc_cnt_l3_pf_dtag + mc_l3_pf_dtag_obs;
      mc_cnt_l3_pf_dinflt <= mc_cnt_l3_pf_dinflt + mc_l3_pf_dinflt_obs;
      mc_cnt_l3_pf_dwtrk <= mc_cnt_l3_pf_dwtrk + mc_l3_pf_dwtrk_obs;
      mc_cnt_l3_pf_dway <= mc_cnt_l3_pf_dway + mc_l3_pf_dway_obs;
      mc_cnt_l3_pf_dmshr <= mc_cnt_l3_pf_dmshr + mc_l3_pf_dmshr_obs;"""
assert old in s
s=s.replace(old,new,1)
# Reset. Find the probebusy reset if present or add after drop reset.
old="""      mc_cnt_l3_pf_probebusy <= '0;"""
if old in s:
    new="""      mc_cnt_l3_pf_probebusy <= '0;
      mc_cnt_l3_pf_dtag <= '0;
      mc_cnt_l3_pf_dinflt <= '0;
      mc_cnt_l3_pf_dwtrk <= '0;
      mc_cnt_l3_pf_dway <= '0;
      mc_cnt_l3_pf_dmshr <= '0;"""
    s=s.replace(old,new,1)
else:
    old="""      mc_cnt_l3_pf_drop <= '0;"""
    assert old in s
    new="""      mc_cnt_l3_pf_drop <= '0;
      mc_cnt_l3_pf_dtag <= '0;
      mc_cnt_l3_pf_dinflt <= '0;
      mc_cnt_l3_pf_dwtrk <= '0;
      mc_cnt_l3_pf_dway <= '0;
      mc_cnt_l3_pf_dmshr <= '0;"""
    s=s.replace(old,new,1)
# Print format and args.
old=""" l3_pf_cand=%0d l3_pf_wait=%0d l3_pf_noport=%0d l3_pf_probebusy=%0d\""""
new=""" l3_pf_cand=%0d l3_pf_wait=%0d l3_pf_noport=%0d l3_pf_probebusy=%0d l3_pf_dtag=%0d l3_pf_dinflt=%0d l3_pf_dwtrk=%0d l3_pf_dway=%0d l3_pf_dmshr=%0d\""""
assert old in s
s=s.replace(old,new,1)
old="""             mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy);"""
new="""             mc_cnt_l3_pf_cand, mc_cnt_l3_pf_wait, mc_cnt_l3_pf_noport, mc_cnt_l3_pf_probebusy,
             mc_cnt_l3_pf_dtag, mc_cnt_l3_pf_dinflt, mc_cnt_l3_pf_dwtrk,
             mc_cnt_l3_pf_dway, mc_cnt_l3_pf_dmshr);"""
assert old in s
s=s.replace(old,new,1)
p.write_text(s)
print('testharness drop-cause telemetry installed')
