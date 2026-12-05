import re
lines = open('verif/regress/remote/hyp8/hyp8_tb.cpp').read().split('\n')
# absent paths from prior run
absent = set('''ex_stage_i__DOT____Vcellout__branch_unit_i__resolved_branch_o
ex_stage_i__DOT__lsu_i__DOT__gen_mmu__DOT__i_g6lc_mmu__DOT__itlb_lu_hit
ex_stage_i__DOT__lsu_i__DOT__i_store_unit__DOT__store_buffer_i__DOT__g1ao_hold_be_q
ex_stage_i__DOT__lsu_i__DOT__i_store_unit__DOT__store_buffer_i__DOT__g1ao_hold_data_q
ex_stage_i__DOT__lsu_i__DOT__i_store_unit__DOT__store_buffer_i__DOT__g1ao_hold_hit
ex_stage_i__DOT__lsu_i__DOT__i_store_unit__DOT__store_buffer_i__DOT__g1ao_hold_pa_q
ex_stage_i__DOT__lsu_i__DOT__i_store_unit__DOT__store_buffer_i__DOT__g1ao_hold_v_q
gen_cache_hpd__DOT__i_cache_subsystem__DOT__genblk1__DOT__i_axi_arbiter__DOT____Vcellout__i_hpdcache_mem_to_axi_read__axi_ar_valid_o
gen_cache_hpd__DOT__i_cache_subsystem__DOT__genblk1__DOT__i_axi_arbiter__DOT__icache_miss_pending_q
gen_cache_hpd__DOT__i_cache_subsystem__DOT__i_g6lc_icache__DOT__cache_en_q
gen_cache_hpd__DOT__i_cache_subsystem__DOT__i_g6lc_icache__DOT__cl_hit
gen_cache_hpd__DOT__i_cache_subsystem__DOT__i_g6lc_icache__DOT__inv_q
gen_cache_hpd__DOT__i_cache_subsystem__DOT__i_g6lc_icache__DOT__state_q
i_frontend__DOT____Vcellout__i_instr_queue__fetch_entry_o
i_frontend__DOT__bp_fire
i_frontend__DOT__icache_vaddr_q
i_frontend__DOT__leftover_pc
i_frontend__DOT__leftover_pending
i_frontend__DOT__leftover_valid
i_smt_thread_select__DOT__gen_smt__DOT__active_q
issue_stage_i__DOT____Vcellout__i_issue_read_operands__branch_predict_o
issue_stage_i__DOT__gen_full_ooo__DOT__i_ooo_dispatch__DOT____Vcellinp__i_rob__retire_tid_i
issue_stage_i__DOT__i_scoreboard__DOT__commit_pointer_q
issue_stage_i__DOT__i_scoreboard__DOT__issue_pointer_q'''.split('\n'))
# For each absent path, find the line and walk up to nearest #if/#endif to determine guard
# Build a simple guard stack per line
guard = []  # list of (cond, line)
import sys
depth_stack = []
cur_conds = []
results = {}
for i,l in enumerate(lines,1):
    s=l.strip()
    m=re.match(r'#if\s+(.+)',s)
    if m:
        cur_conds.append((m.group(1),i)); continue
    if re.match(r'#else',s):
        if cur_conds: cur_conds[-1]=('ELSE:'+cur_conds[-1][0],cur_conds[-1][1])
        continue
    if re.match(r'#endif',s):
        if cur_conds: cur_conds.pop()
        continue
    for p in absent:
        if p in l:
            results.setdefault(p,[]).append((i,' && '.join(c for c,_ in cur_conds) or 'UNGUARDED'))
for p in sorted(results):
    for ln,g in results[p]:
        print(f"{ln:5d} [{g}]  {p[:80]}")
