module cfgprobe;
  import g6lc_hyp_pkg::*;
  initial begin
    $display("AES3 AesStages=%0d AluStages=%0d IqSteer=%0d Decode=%0d",
             g6lc_config_pkg::HypCfg.AesStages,
             g6lc_config_pkg::HypCfg.AluStages,
             g6lc_config_pkg::HypCfg.IqSteerStages,
             g6lc_config_pkg::HypCfg.DecodeStages);
    if (g6lc_config_pkg::HypCfg.AesStages != 3) $fatal(1, "AES3 not bound");
    $display("hyp_cfg_ok=%0d", hyp_cfg_ok(g6lc_config_pkg::HypCfg));
    $finish;
  end
endmodule
