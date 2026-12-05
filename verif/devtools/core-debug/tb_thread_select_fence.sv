// Verifies the quantum-survives-flush fix (mc_all_harts_present root cause #2).
// Sparse fetch_fire + periodic flush_i pulses mimicking the census `fence`
// (FENCE -> flush_if -> quantum reset under the OLD quantum_d). Pre-fix quantum
// could never reach Q_MAX -> sibling starved. Post-fix quantum holds across the
// flush pulses and reaches Q_MAX -> quantum switch fires.
`timescale 1ns/1ps
module tb_thread_select_fence;
  import config_pkg::*;

  localparam config_pkg::g6lc_cfg_t CFG =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic fetch_fire, issue_fire, flush, hold, drain_ready, commit;
  logic drain_killable, head_wfi, head_plain, id_uniss, iq_valid, t0_imm, trap_hold;
  logic [CFG.NrHarts-1:0] hart_ready, hart_dmiss, hart_imiss, hart_block, pause_hint;
  logic [CFG.VLEN-1:0] head_pc;
  logic drain_force, drain_force_wfi, drain_force_abs, drain_forced;
  logic [CFG.VLEN-1:0] drain_force_pc;
  logic quiesce, switch, t0_extra, switch_on_miss, switch_on_quantum, switch_on_starve;
  logic [$clog2(CFG.NrHarts > 1 ? CFG.NrHarts : 2)-1:0] active_hart;

  g6lc_thread_select #(.G6LCCfg(CFG)) dut (
    .clk_i(clk), .rst_ni(rst_n),
    .fetch_fire_i(fetch_fire), .issue_fire_i(issue_fire), .flush_i(flush),
    .hold_i(hold), .drain_ready_i(drain_ready), .commit_i(commit),
    .drain_killable_i(drain_killable), .head_wfi_i(head_wfi),
    .head_plain_i(head_plain), .head_pc_i(head_pc),
    .drain_force_o(drain_force), .drain_force_wfi_o(drain_force_wfi),
    .drain_force_abs_o(drain_force_abs), .drain_forced_o(drain_forced),
    .drain_force_pc_o(drain_force_pc), .quiesce_o(quiesce),
    .id_uniss_i(id_uniss), .iq_valid_i(iq_valid), .t0_imm_i(t0_imm),
    .trap_hold_i(trap_hold),
    .hart_ready_i(hart_ready), .hart_dmiss_i(hart_dmiss),
    .hart_imiss_i(hart_imiss), .hart_block_i(hart_block),
    .pause_hint_i(pause_hint),
    .active_hart_o(active_hart), .switch_o(switch), .t0_extra_o(t0_extra),
    .switch_on_miss_o(switch_on_miss), .switch_on_quantum_o(switch_on_quantum),
    .switch_on_starve_o(switch_on_starve)
  );

  int cyc = 0;
  int switch_count = 0;
  int first_switch_cyc = -1;
  logic [1:0] seen_active = '0;

  always @(posedge clk) begin
    if (rst_n) begin
      cyc <= cyc + 1;
      seen_active[active_hart] <= 1'b1;
      if (switch) begin
        switch_count <= switch_count + 1;
        if (first_switch_cyc < 0) first_switch_cyc <= cyc;
        $display("[TB*] SWITCH cyc=%0d -> active=%0d reason q=%b m=%b s=%b", cyc, active_hart, switch_on_quantum, switch_on_miss, switch_on_starve);
      end
      if ((cyc % 5000) == 0)
        $display("[TB*] cyc=%0d active=%0d sw=%0d switches=%0d first=%0d", cyc, active_hart, switch, switch_count, first_switch_cyc);
      if (cyc == 60000) begin
        $display("[TB*] DONE switches=%0d first_switch=%0d active_seen=%b", switch_count, first_switch_cyc, seen_active);
        $finish;
      end
    end
  end

  initial begin
    // Sparse fetch_fire (1/10 cyc). Backlogged IQ head. id_uniss flicker.
    // NEW: flush_i pulses every ~150 cycles (~15 fetch grants apart) to mimic a
    // FENCE in a tight census loop -- under the OLD quantum_d each pulse reset
    // quantum_q so Q_MAX=4096 was unreachable.
    issue_fire=0; hold=0; drain_ready=1; commit=0;
    drain_killable=1; head_wfi=0; head_plain=1; head_pc='0;
    id_uniss=0; iq_valid=1; t0_imm=0; trap_hold=0;
    hart_ready=2'b11; hart_dmiss=0; hart_imiss=0; hart_block=0; pause_hint=0;
    fetch_fire=0; flush=0;
    repeat (5) @(posedge clk);
    rst_n = 1;
    forever begin
      @(posedge clk);
      fetch_fire <= (cyc % 10 == 0);
      id_uniss  <= (cyc % 7 == 3);
      commit    <= (cyc % 7 == 0);
      flush     <= (cyc % 150 == 0);   // periodic fence-like frontend flush
    end
  end
endmodule
