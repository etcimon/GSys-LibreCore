def patch(path, subs):
    s=open(path).read()
    for old,new in subs:
        if old not in s: print("MISS:",path,repr(old[:60])); return False
        s=s.replace(old,new,1)
    open(path,'w').write(s); print("OK",path); return True
clus_subs=[
 ("    parameter logic [63:0] GuardCtrlBytes = 64'h0,\n    parameter int unsigned AXI_ADDR_WIDTH",
  "    parameter logic [63:0] GuardCtrlBytes = 64'h0,\n    // Secondary-core boot-hold length in cycles before the IPI/timeout\n    // release (the `rel` term below). Default preserves the historical\n    // 200000; directed benches may override (e.g. -G...BootHoldCyc) to\n    // shorten the held-secondary wait without touching the release logic.\n    parameter logic [17:0] BootHoldCyc = 18'd200000,\n    parameter int unsigned AXI_ADDR_WIDTH"),
 ("  localparam bit BOOT_HOLD = (NC > 1) && (G6LCCfg.NrHarts > 1);\n  localparam logic [17:0] BOOT_HOLD_CYC = 18'd200000;",
  "  localparam bit BOOT_HOLD = (NC > 1) && (G6LCCfg.NrHarts > 1);"),
 ("assign rel = (boot_hold_q >= BOOT_HOLD_CYC) || ipi_seen_q[c];",
  "assign rel = (boot_hold_q >= BootHoldCyc) || ipi_seen_q[c];"),
]
tb_subs=[
 ("  parameter int unsigned DramLatency       = 0\n) (",
  "  parameter int unsigned DramLatency       = 0,\n  // Secondary-core boot-hold length forwarded to g6lc_cluster.BootHoldCyc.\n  // Default 200000 preserves release timing; directed benches may override\n  // via -G...BootHoldCyc to shorten the held-secondary wait.\n  parameter logic [17:0] BootHoldCyc       = 18'd200000\n) ("),
 ("    .IDENTITY_FAST  ( 1'b1                ),",
  "    .IDENTITY_FAST  ( 1'b1                ),\n    .BootHoldCyc    ( BootHoldCyc         ),"),
]
for r in ["repo","repo-pgo"]:
    b="/opt/testharness/%s/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"%r
    patch(b+"/src/g6lc_cluster.sv",clus_subs)
    patch(b+"/tb/g6lc_testharness.sv",tb_subs)
