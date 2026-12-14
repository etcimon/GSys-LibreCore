
## LSU-load hang anatomy (rng5b @213.9M, tracedb sweep)
- NOT a wedged MSHR: missunit mshr_paddr WALKS +0x8000 per hang-dump
  (61000000 -> 61080000 over ~50 dumps) => serial cacheable misses completing.
- Wedge is the SB-head load: issued=1 valid=0 halt=1 mem_req=0, LSQ done=0,
  lsu_rdy=0, D$ ld-port data_req=1 gnt=0 miss_nc=1.
- Hypothesis: non-cacheable load (miss_nc=1) starved/never issued while
  missunit serially drains a 32KB-stride miss stream; OR nc-load bypass path
  deadlocks against in-flight MSHR. Investigate miss_nc bypass + load-port
  arbitration vs missunit serialization.

## LSU-load hang — refined anatomy (field decode @g6lc_core.sv:2942-2974)
- LU req line: load paddr=00000081874968 (kernel), miss_nc[1]=1 => NON-CACHEABLE
  (is_inside_cacheable_regions=0 for this region; usbpcie payload => likely MMIO).
- D$ ld-port: miss_req=0 miss_ack=0 miss_rtrn=0, missunit st=0 mshr_vld=1.
- adp = i_adapter: rvld=dcache_rtrn_vld_q=0, d1st=dcache_first_q=1, sinv=self_inval_pend_q=0
  => NO return data pending in dcache adapter; port-1 miss never returned.
- missunit mshr_paddr walks +0x8000/dump = serial CACHEABLE misses (0x61xxxxx) being
  serviced; the nc load on port1 is starved or its nc return path never fires.
- KEY: nc loads take miss_o=~nc=0 path (wt_dcache_missunit.sv:430) => no MSHR-fill;
  return must come via adapter nc/rtrn path. Wedge = nc-load never gets response.
- Files: wt_dcache_missunit.sv:428-434 (mshr_vld_d/miss_o), :703-741 (rtrn decode),
  :824/892/913/1006 (mem_req_c.rtype=DCACHE_LOAD_REQ for nc); wt_dcache_ctrl.sv:201
  (miss_nc_o); g6lc_core.sv:2952-2974 (hang dump field map).
- NEXT: trace nc-load mem_req issue + adapter nc-return handshake; check whether
  serial cacheable MSHR stream blocks the nc port's mem_req arbitration.

## LSU-load hang — ctrl/adapter wedge hypothesis (analysis cont.)
- wt_dcache_ctrl is PER-PORT single FSM (req_port_i one port; wt_dcache
  instantiates NumPorts). Port-1 (load) ctrl: data_req=1 gnt=0, miss_req=0
  => ctrl is NOT in IDLE accepting; stuck in a state that neither grants nor
  issues miss (MISS_WAIT / replay / waiting a return that never comes).
- nc loads: miss_nc_o=1 (wt_dcache_ctrl.sv:201). miss_o=~nc=0 in missunit =>
  nc miss does NOT allocate MSHR-fill; return must come via adapter nc path.
- wt_axi_adapter.sv converts AXI beats -> dcache_rtrn line fills; nc single-
  beat return path differs (dcache_first_q / rtrn_type). adp rvld=0 => no
  return beat pending => either AXI read never issued or response dropped.
- LEAD: serial cacheable MSHR stream (missunit single-entry) may starve the
  nc load's AXI read issue, OR the nc load's ctrl is wedged awaiting a
  miss_ack/rtrn for a request the missunit never allocated (nc => miss_o=0).
- CONFIRM via hyp8-netwitness-wfix2-rng5b [hang] dumps @~213M + add
  +smt_flow/ctrl-state probe if needed. Files: wt_dcache_ctrl.sv FSM
  (:222+ gen_fsm_hit0 / staged arm), wt_axi_adapter.sv (:583+ rtrn pipeline).

## LSU-load hang — refined mechanism (ctrl FSM + adapter)
- Port-1 ctrl stuck in MISS_RTRN_V (or MISS_WAIT): issued miss+mem_req earlier,
  missunit serviced it (MSHR freed -> now walks cacheable misses), but the
  return beat never reached ctrl => miss_rtrn_vld=0 forever, data_req=1 gnt=0.
- nc loads: miss_o=0 (no fill) but STILL allocate MSHR + mem_req(nc=1) +
  wait LOAD_ACK. cl_write_en suppressed by ~nc => no line fill, data returns
  via adapter as DCACHE_LOAD_ACK single/few beats.
- wt_axi_adapter: dcache_rtrn_vld_d=axi_rd_last (:899), rd tracker pop on
  last beat (:913), rtrn_type=DCACHE_LOAD_ACK (:852). nc single-beat vs
  multi-beat line-fill beat-count/rd-tracker mismatch is prime suspect.
- CONFIRM: wfix2-rng5b [hang] dumps — check if mshr_paddr ever ==81874968
  region or if a prior port-1 miss's return was dropped. Also grep log for
  [wta2]/adapter AXI read records near hang for a missing last-beat.

## Hang repro landscape + model/config split (tracedb sweep)
- TWO cache subsystems: netboot target g6lc64_hyp8_netboot = WT (wt_dcache_*);
  g6lc64_hyp8_mc = HPDCACHE_WT (hpdcache rtab/MSHR). mc-casdiag hang @6k cyc is
  HPDCACHE path => DIFFERENT defect, NOT the netboot wt_dcache hang. Do not
  conflate; [hpd-*] probes are HPDCACHE-only.
- netbootw2 @141k: hang.fu1.op39 LW but DIFFERENT signature: cacheable
  paddr=0x10000014, miss_nc=0, mshr_vld=0 (MSHR empty), wbuf valid=01
  tx_vld=1 => store-TX in flight blocking; po_match=0 wbuf_fwd_hit=0.
  => hang class has VARIANTS (nc-load-starve vs wbuf-tx-blocked vs ...).
- Fast WT-netboot repros (same model_sha f50c2e6d): netbootw3 @57k (op38 SD),
  netbootw4 @139k (op28 FENCE), netbootw2 @141k (op39 LW), netbootw5/6 @305k.
  rng5b @213M is the SLOWEST, not the only repro.
- Each variant likely needs its own root-cause; treat hang.fu* as a family.

## nc-load hang — missunit arbitration + lost-return mechanism
- missunit is SINGLE-MSHR; port picked by lzc priority encoder over
  miss_req_masked_d (wt_dcache_missunit.sv:367-381). mask_reads=mshr_vld_q
  (:843) masks READS while a miss occupies MSHR (writes still flow).
- load_tx_collision (:351-362) masks a load whose line matches an in-flight
  store TX (tx_vld_i) — anti-deadlock for ST->LD streams.
- BUT dump shows miss_req[1]=0 => nc load's ctrl never presents miss_req;
  wedge is UPSTREAM in port-1 ctrl (stuck awaiting a return), not arbitration.
- miss_rtrn_vld_o is a 1-cycle pulse (mem_rtrn_vld_i&&LOAD_ACK&&mshr_vld_q,
  :705-708) — if ctrl isn't in MISS_RTRN state when it fires, return is LOST
  => ctrl waits forever. PRIME SUSPECT: state/handshake mismatch loses the
  single-cycle miss_rtrn pulse, OR adapter drops the nc single-beat return.
- To confirm: need [hang] dump showing ctrl state_q + whether a prior port-1
  miss's mem_rtrn fired without ctrl sampling. wfix2-rng5b will capture.

## nc-load hang — ctrl MISS_WAIT pulse-loss mechanism (wt_dcache_ctrl.sv)
- Staged FSM (DcacheHitExtra=2): MISS_REQ --miss_ack_i--> MISS_WAIT
  --miss_rtrn_vld_i--> MISS_RTRN_W --> MISS_RTRN_V --> IDLE+rvalid (:503-549).
- miss_rtrn_vld_i is a 1-CYCLE pulse from missunit (mem_rtrn&&LOAD_ACK&&
  mshr_vld_q). It ONLY advances the FSM if ctrl is in MISS_WAIT (or KILL_MISS
  :513/:578). If it fires while ctrl is in MISS_REQ/IDLE/other => PERMANENTLY
  LOST => ctrl waits in MISS_WAIT forever => data_req=1 gnt=0 hang.
- nc loads return fast (single beat, no line fill) => smallest miss_ack->
  rtrn gap => most exposed to pulse-loss if any arbitration/kill/replay
  interleaves. cacheable fills have huge latency => pulse always lands in
  MISS_WAIT => safe. EXPLAINS why nc/MMIO loads hang but cacheable don't.
- FIX DIRECTIONS (pick after rng5b [hang] confirms ctrl state_q):
  (a) hold miss_rtrn_vld_i until ctrl consumes (level not pulse), or
  (b) missunit re-asserts rtrn_vld while ctrl hasn't left MISS_WAIT, or
  (c) ctrl samples rtrn_vld in MISS_REQ too / adds timeout->replay.
- wt_dcache_ctrl.sv:510-549 MISS_WAIT/RTRN states; :316-326 hit0 arm same.

## Hang repro status (fast-repro attempt)
- Launched hyp8-hangrepro-netbootw3-wfix2 (netbootw3 elf sha 7dc63cbc on
  wfix2): ran PAST 800k cycles with 0 hangs => netbootw3's @57k hang does
  NOT reproduce on current RTL (old-model f50c2e6d artifact, already fixed).
- netbootw* hangs = historical/already-resolved variants. CURRENT hang is
  specifically rng5b nc-load @~213M + toutfix @~243M (both ~200M, hours out).
- wfix2-rng5b (pid 1925597) is the real repro vehicle; at ~7M/200M.
- Hang fix is BLOCKED on [hang] dump confirming ctrl state_q (MISS_WAIT vs
  KILL_MISS). Do NOT implement pulse-loss fix blind.

## nc-load hang — adapter AXI read-path analysis (wt_axi_adapter.sv)
- nc load: dcache_data.size={1'b0,access_size} (size[2]=0) => axi_rd_blen=0
  => single-beat AXI read; axi_rd_last fires on that beat (:1116) =>
  dcache_rtrn_vld_d=axi_rd_last (:899) => mem_rtrn LOAD_ACK => missunit
  load_ack => miss_rtrn_vld_o pulse => ctrl MISS_RTRN. Path looks correct.
- cacheable fill: size=3'b111 => size[2]=1 => AxiRdBlenDcache full-line burst.
- Remaining suspects for lost return: rd-tracker tid mismatch (:600-650),
  nc single-beat vs tracker beat-count, OR ctrl not in MISS_WAIT at pulse.
- physdbg-wfix2 repro (diverse LSU hangs @~16M) launched to confirm state_q.

## *** IMPOSSIBLE-READ FIX VERIFIED (mechanism level) ***
Fault window c=22671928, set 0xd2, victim tag 0x81248 -> way2:
- BUGGY (wprobe): wt_word ways=04 ack=0 data=ffffffff81403d40 @22671928,
  then ack=1 @22671929 = stale store COMMITTED donor data into victim way2.
- wfix AND wfix2: wt_refill tag=81248 way=2 @22671928 present, but NO
  wt_word ways=04 data=ffffffff81403d40 commit => leg_stale_wr masked it
  (wr_req_o->0, no ack, store retries/drops). Residual guards also clean.
- All hit=04 (way2) reads return correct 4f5990; only wt_word in window is
  @22672043 data=4f5990 (legit self-correcting store). NO hit=04+
  result=ffffffff81403d40 impossible-read signature anywhere.
- hit=00 result=ffffffff81403d40 @22671941 is a MISS-path rd_data_o
  don't-care (hit=00=no way match), not a real wrong read.
VERDICT: stale-way-select store-write defect FIXED in both wfix (leg) and
wfix2 (leg+check_wr+fixup). Runs continuing to exit/budget.

## LSU-HANG: miss_rtrn pulse-chain fully mapped (wt_dcache path)
Return-valid is a SINGLE-CYCLE pulse end-to-end:
- wt_axi_adapter.sv:899  dcache_rtrn_vld_d = axi_rd_last  (only LAST read beat)
- :1027 dcache_rtrn_vld_q <= _d  => dcache_rtrn_vld_o = 1-cycle pulse = mem_rtrn_vld_i
- wt_dcache_missunit.sv:703-708 miss_rtrn_vld_o[port] = mem_rtrn_vld_i &&
  rtype==DCACHE_LOAD_ACK && mshr_vld_q  => 1-cycle pulse to the ctrl port
- wt_dcache_missunit.sv:428 mshr_vld_d clears on load_ack (paired w/ rtrn)
- wt_dcache_missunit.sv:430 miss_o = ~nc  => nc misses alloc MSHR + ack but
  issue NO cacheable fill; nc data returns via adapter single-beat LOAD_ACK
- wt_dcache_ctrl.sv: MISS_WAIT samples miss_rtrn_vld_i (:518); MISS_RTRN_W/V
  2-cycle DcacheHitExtra==2 staging then emit. KILL_MISS also samples (:579).
  rtrn pulse is LOST if ctrl not in {MISS_WAIT,KILL_MISS} that exact cycle.
LOSS candidates (need [hang] dump state_q to pick):
  (a) rtrn pulse fires before ctrl reaches MISS_WAIT (fast nc return vs
      miss_ack->MISS_WAIT 1-cycle register delay + replay/kill detour)
  (b) upstream drop: nc AXI read never issued / last beat lost / adapter
      dcache_rd_pop miscount => mem_rtrn_vld_i never fires
  (c) miss_replay_i detour out of MISS_REQ window desyncs ack/rtrn pairing
physdbg-wfix2 @8.8M/16M still clean; rng5b @~200M; netbootw3 clean=old artifact.

## Hang instrument: dbg_ctrl_st_o added (wfix3)
wt_dcache_ctrl.sv: +output [3:0] dbg_st_o = int(state_q) (enum: IDLE0 READ1
READ_WAIT2 READ_V3 MISS_REQ4 MISS_WAIT5 MISS_RTRN_W6 MISS_RTRN_V7 KILL_MISS8
KILL_MISS_ACK9 REPLAY_REQ10 REPLAY_READ11).
wt_dcache.sv: +output [NumPorts-1:0][3:0] dbg_ctrl_st_o; wired per read-port
ctrl, tie-off store port + disabled else-branch. wt_cache_subsystem: left open.
g6lc_core.sv D$ ld-port dump: +"| cst=%0d" = dbg_ctrl_st_o[1].
Built work-ver-hyp8-wfix3 (439s OK). Launched hyp8-pciebm-wfix3 (pciebm elf
sha 94fc5ae2, wedged @1.9M on v7) -> fast repro w/ ctrl state at hang.
KEY discriminator once [hang] cst= appears:
  cst=5 (MISS_WAIT) + adp rvld=0 + missunit IDLE => rtrn pulse LOST (fired
    while ctrl elsewhere) OR never issued upstream.
  cst=4 (MISS_REQ) => stuck awaiting miss_ack (missunit mask_reads deadlock).
  cst=6/7 => stuck in DcacheHitExtra staging.
  cst=0 (IDLE) => different wedge entirely.

## *** HANG ROOT-CAUSE: ctrl stuck in MISS_WAIT, nc return lost ***
pciebm reproduces DETERMINISTICALLY at cyc=1895019 on wfix3 (=v7). First
hang: SB head op39 LW pc=802000f0; LU req paddr=80200310 miss_nc=1;
D$ ld-port: miss_req=0 miss_rtrn=0 adp rvld=0 missunit st=0(IDLE)
mshr_vld=1 mshr_paddr=0x61xxxxx(walks cacheable) **cst=5=MISS_WAIT**.
axiprobe: AR 80200310 @1896077 -> R beats 1896078(nonlast)+1896079(last).
Data RETURNED to adapter but ctrl never left MISS_WAIT => miss_rtrn_vld_i
pulse LOST between adapter->missunit->ctrl, OR never generated.
mshr_paddr walking 0x61000xxx..0x611xxxxx across dumps = missunit servicing
OTHER ports

## *** HANG ROOT-CAUSE: ctrl stuck in MISS_WAIT, nc return lost ***
pciebm reproduces DETERMINISTICALLY at cyc=1895019 on wfix3 (=v7). First
hang: SB head op39 LW pc=802000f0; LU req paddr=80200310 miss_nc=1;
D$ ld-port: miss_req=0 miss_rtrn=0 adp rvld=0 missunit st=0(IDLE)
mshr_vld=1 mshr_paddr=0x61xxxxx(walks cacheable) cst=5=MISS_WAIT.
axiprobe: AR 80200310 @1896077 -> R beats 1896078(nonlast)+1896079(last).
Data RETURNED to adapter but ctrl never left MISS_WAIT => miss_rtrn_vld_i
pulse LOST between adapter->missunit->ctrl, OR never generated.
mshr_paddr walking 0x61000xxx..0x611xxxxx = missunit servicing OTHER ports
cacheable misses fine; only port1 nc return lost. 1496 hang dumps.
NOTE: 2 R beats for the nc load (not single-beat) - adapter reads bus word.
INSTRUMENT (wfix3 rebuild): wt_dcache_ctrl dbg_rtrn always_ff logs every
miss_rtrn_vld_i as "[rtrn] t= st= consumed=" where consumed=(st in
{MISS_WAIT,KILL_MISS}). Relaunched hyp8-pciebm-wfix3b -> decisive:
  consumed=0 pulse => ctrl-side loss (pulse fired in non-sampling state)
  consumed=1 yet hang  => pulse was another return; port1 return never made
  no [rtrn] for it     => missunit suppressed (mshr_vld_q=0/rtype/port)
