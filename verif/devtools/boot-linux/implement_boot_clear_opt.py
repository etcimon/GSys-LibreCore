from pathlib import Path

def rep(path, old, new):
    p=Path(path); b=p.read_bytes()
    old=old.encode();new=new.encode()
    if new in b:
        print('already',path);return
    assert old in b, (path,old[:80])
    p.write_bytes(b.replace(old,new,1));print('patched',path)

# simulation memory users: parameter chain endpoint -> native -> attach -> harness
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_checkpoint_endpoint.sv',
'''  parameter int unsigned TimeoutCycles = 4096,
  parameter type req_t''',
'''  parameter int unsigned TimeoutCycles = 4096,
  // Simulation-model boot optimization. 1 preserves the legacy initial
  // power-cut volatile-RAM clear; 0 leaves the preloaded boot image intact.
  parameter bit BootPowerCut = 1'b1,
  parameter type req_t''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_checkpoint_endpoint.sv',
'''      .NumProducers(NumProducers), .ModelBytes(int'(Cfg.ModelBytes)),
      .RawFlashBytes(RawFlashBytes), .RamRspCycles(RspCycles), .FlashRspCycles(RspCycles),
      .TimeoutCycles(TimeoutCycles)
''',
'''      .NumProducers(NumProducers), .ModelBytes(int'(Cfg.ModelBytes)),
      .RawFlashBytes(RawFlashBytes), .RamRspCycles(RspCycles), .FlashRspCycles(RspCycles),
      .TimeoutCycles(TimeoutCycles), .BootPowerCut(BootPowerCut)
''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_checkpoint_model.sv',
'''  parameter int unsigned TimeoutCycles = 4096,
''',
'''  parameter int unsigned TimeoutCycles = 4096,
  // The initial boot-cut models volatile RAM losing the testbench preload.
  // Runtime power cuts always retain that semantic; BootPowerCut=0 only
  // optimizes the artificial initial preload wipe for boot acceptance runs.
  parameter bit BootPowerCut = 1'b1,
''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_checkpoint_model.sv',
'''    .power_cut_i(power_cut_i || boot_cut_q), .save_i(prepare_ram), .restore_i(1'b0),
''',
'''    .power_cut_i(power_cut_i || (BootPowerCut && boot_cut_q)), .save_i(prepare_ram), .restore_i(1'b0),
''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_native_ckpt.sv',
'''  parameter bit BootRecovery = 1'b1,
  parameter type policy_t''',
'''  parameter bit BootRecovery = 1'b1,
  parameter bit BootPowerCut = 1'b1,
  parameter type policy_t''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_native_ckpt.sv',
'''    .RspCycles(RspCycles), .TimeoutCycles(TimeoutCycles),
    .req_t(req_t), .resp_t(resp_t), .ctrl_req_t(ctrl_req_t), .ctrl_resp_t(ctrl_resp_t)
''',
'''    .RspCycles(RspCycles), .TimeoutCycles(TimeoutCycles), .BootPowerCut(BootPowerCut),
    .req_t(req_t), .resp_t(resp_t), .ctrl_req_t(ctrl_req_t), .ctrl_resp_t(ctrl_resp_t)
''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_attach.sv',
'''  parameter bit CkptBootRecovery = 1'b1,
  parameter int unsigned DramClass''',
'''  parameter bit CkptBootRecovery = 1'b1,
  parameter bit CkptBootPowerCut = 1'b1,
  parameter int unsigned DramClass''')
# attach native instantiation line region
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/storamic/g6lc_storamic_attach.sv',
'''      .TimeoutCycles(CkptTimeoutEff), .BootRecovery(CkptBootRecovery),
''',
'''      .TimeoutCycles(CkptTimeoutEff), .BootRecovery(CkptBootRecovery),
      .BootPowerCut(CkptBootPowerCut),
''')
# harness define-controlled parameter and pass
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
'''  localparam int unsigned STORAMIC_CKPT_TIMEOUT =
      (64'(STORAMIC_CKPT_WORDS) * 64'd256 > 64'hffff_ffff)
          ? 32'hffff_ffff
          : int'(64'(STORAMIC_CKPT_WORDS) * 64'd256);
''',
'''  localparam int unsigned STORAMIC_CKPT_TIMEOUT =
      (64'(STORAMIC_CKPT_WORDS) * 64'd256 > 64'hffff_ffff)
          ? 32'hffff_ffff
          : int'(64'(STORAMIC_CKPT_WORDS) * 64'd256);
`ifdef G6LC_STORAMIC_CKPT_NO_BOOT_CLEAR
  localparam bit STORAMIC_CKPT_BOOT_POWER_CUT = 1'b0;
`else
  localparam bit STORAMIC_CKPT_BOOT_POWER_CUT = 1'b1;
`endif
''')
rep('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv',
'''    .CkptRawFlashBytes(STORAMIC_CKPT_FLASH), .CkptRspCycles(STORAMIC_CKPT_RSP),
    .CkptTimeoutCycles(STORAMIC_CKPT_TIMEOUT)
''',
'''    .CkptRawFlashBytes(STORAMIC_CKPT_FLASH), .CkptRspCycles(STORAMIC_CKPT_RSP),
    .CkptTimeoutCycles(STORAMIC_CKPT_TIMEOUT),
    .CkptBootPowerCut(STORAMIC_CKPT_BOOT_POWER_CUT)
''')
# build harness env knob
rep('verif/regress/remote/hyp8/hyp8-build-harness.sh',
'''if [[ "${HYP8_STORAMIC_CKPT:-0}" == "1" ]]; then
  TARGET_VLT_DEFS="$TARGET_VLT_DEFS -DG6LC_STORAMIC_CKPT"
''',
'''if [[ "${HYP8_STORAMIC_CKPT:-0}" == "1" ]]; then
  TARGET_VLT_DEFS="$TARGET_VLT_DEFS -DG6LC_STORAMIC_CKPT"
  [[ "${HYP8_STORAMIC_CKPT_NO_BOOT_CLEAR:-0}" == "1" ]] &&
    TARGET_VLT_DEFS="$TARGET_VLT_DEFS -DG6LC_STORAMIC_CKPT_NO_BOOT_CLEAR"
''')
