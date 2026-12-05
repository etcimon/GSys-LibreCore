from pathlib import Path
p=Path('/opt/testharness/runs/rvfi-samecycle-leaf/g6lc_rvfi.sv')
s=p.read_text()
anchor='''  //----------------------------------------------------------------------------------------------------------
  // PACK
  //----------------------------------------------------------------------------------------------------------
'''
insert='''  logic [G6LCCfg.NrCommitPorts-1:0] commit_paddr_visible;
  logic [G6LCCfg.NrCommitPorts-1:0][G6LCCfg.PLEN-1:0] commit_paddr_value;
  always_comb begin
    for (int unsigned i = 0; i < G6LCCfg.NrCommitPorts; i++) begin
      commit_paddr_visible[i] = mem_q[commit_pointer[i]].paddr_valid;
      commit_paddr_value[i]   = mem_q[commit_pointer[i]].lsu_paddr;
      if (instr.st_push_valid && (instr.st_push_tid == commit_pointer[i])) begin
        if (!commit_paddr_visible[i]) commit_paddr_value[i] = instr.st_push_paddr;
        commit_paddr_visible[i] = 1'b1;
      end
      if (instr.amo_push_valid && (instr.amo_push_tid == commit_pointer[i])) begin
        if (!commit_paddr_visible[i]) commit_paddr_value[i] = instr.amo_push_paddr;
        commit_paddr_visible[i] = 1'b1;
      end
    end
  end

'''
assert anchor in s
s=s.replace(anchor,insert+anchor,1)
old='''      rvfi_instr_o[i].mem_paddr <=
          mem_q[commit_pointer[i]].paddr_valid
              ? mem_q[commit_pointer[i]].lsu_paddr : mem_paddr;
'''
new='''      rvfi_instr_o[i].mem_paddr <=
          commit_paddr_visible[i] ? commit_paddr_value[i] : mem_paddr;
'''
assert old in s
s=s.replace(old,new,1)
assert '|-> mem_q[commit_pointer[gi]].paddr_valid)' in s
s=s.replace('|-> mem_q[commit_pointer[gi]].paddr_valid)','|-> commit_paddr_visible[gi])',1)
p.write_text(s)
print('patched')
