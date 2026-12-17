// Copyright (c) 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Parameterized configuration-legality check harness for g6lc_config_pkg ->
// build_config_pkg::build_config -> config_pkg::check_cfg.

module tb_g6lc_cfg_check;
  localparam config_pkg::g6lc_cfg_t CS =
      build_config_pkg::build_config(g6lc_config_pkg::g6lc_cfg);
  initial begin
    $display("CFG OK NrIssue=%0d NrALU=%0d NrWb=%0d NrCmt=%0d FW=%0d IPF=%0d LineBuf=%0d MultiAlu=%0d",
             CS.NrIssuePorts, CS.NrALUs, CS.NrWbPorts, CS.NrCommitPorts,
             CS.FETCH_WIDTH, CS.INSTR_PER_FETCH, CS.IcacheLineBufEn, CS.MultiAluWbEn);
    config_pkg::check_cfg(CS);
    $display("PASS tb_g6lc_cfg_check");
    $finish;
  end
endmodule
