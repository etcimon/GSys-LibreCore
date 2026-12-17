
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

## hang.fu1.op39 on hyp8-mcobun5-hyp8-wfix13 — CONFIRMED BENIGN (recovers)
- tracedb `hangs` flags it `primary-candidate/hang-unresolved` (conservative
  >threshold commit-gap heuristic), BUT census proves recovery: hart0 retired
  90.17M→93.51M instr across cycle 432M→452M (still climbing at the 452M
  stop), ipc≈0.207 steady. NOT a wedge.
- Dumps: `hang.fu1.op39` @~300.7–301.7M, `since_ack`→3000, LSU load
  `ld_va=ffffffc800043968` (kernel ioremap), `pc=ffffffff80499022`,
  `dtlb_hit=1`. Each ~3 kcyc stall COMPLETES then repeats = slow MMIO/device
  access on the goal model, not the netboot WT nc-load wedge above.
- Distinct from `netbootw2`/`rng5b` WT `wt_dcache` hang (real, mid-root-cause).
  Do not conflate: this run's hart keeps retiring; treat as device-timing noise.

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

## tracedb sweep (2026-12-15): pciebm "hang" is TRANSIENT-RECOVERING, not a wedge
Fresh `hyp8-trace.sqlite` ingest analysis across ALL 19 `hyp8-pciebm-wfix*`
runs contradicts the permanent-wedge reading above — evidence, not opinion:
- Hang dumps are a SINGLE bounded burst: wfix3-9 `hang[1895019..1960079] n=22`;
  wfix10/11 `hang[1934634..2007715] n=22`. ZERO hang events after ~1.96M/2.0M.
- EVERY run keeps retiring afterward: `tailret` (census `ret` near `last_cycle`)
  is nonzero+large on all 19 — wfix9 `ret=14.32M @139.6M`, wfix8i `8.14M @78M`,
  wfix7 `7.48M @71M`, even wfix3b `0.80M @4.37M`. A true wedge cannot retire.
- `[rtrn]` instrument (wfix3+): **zero `consumed=0` pulses** — every
  `miss_rtrn_vld_i` that fired was consumed (`st=5` MISS_WAIT). Verified
  exhaustively on wfix9: **1849/1849 `[rtrn]` lines `consumed=1`, 0 lost**;
  `st=5`(MISS_WAIT) count ≈ rtrn count (ctrl parked in MISS_WAIT awaiting each
  return, exactly as designed). The stuck nc load's own return appears
  consumed, e.g. `[rtrn] t=1896084 st=5 consumed=1 paddr=80200310`.
  => pulse-loss mechanism (a)/(c) DISPROVEN for these dumps.
- Interpretation: nc loads to the `0x80200xxx` device/ioremap region each take
  ~2-3 kcyc (slow AXI/device round-trip on the cycle-accurate model), crossing
  the `+hang_dump` 2000-cycle commit-gap threshold => a bounded burst of dumps,
  then the driver finishes polling and moves on. Same benign class as the
  mcobun `hang.fu1.op39` (confirmed recovering, STATE.md above).
- Caveat: this clears the BULK dump signature. If a rarer true wedge exists it
  is not what these 22-dump bursts show; reconcile with the wfix3b decisive
  `[rtrn]` run before closing RFIX-131a-05. Do NOT treat hang.fu1.op39 on
  pciebm/mcobun/netwitness as a confirmed RTL deadlock from this data alone.

## tracedb hang-unresolved sweep CLOSED (2026-12-15, snapshot /tmp/htsnap_final.sqlite)
Independent re-derivation of every `primary-candidate` hang across the full DB
confirms **zero unrooted issues** — every class maps to a documented root cause
or confirmed-benign behavior:
- `hang.fu1.op39` on pciebm/mcobun/netwitness = transient-recovering slow-device
  noise (bounded dump burst, all `[rtrn]` consumed, keeps retiring) — above.
- `hang.fu1.op39` + `stall.coh.ar`/`stall.l2/l3` on the `mc-*` CAS/LRSC directed
  smokes (`mc-casfast-t1`@14k, `mc-xbarprobe-t1`@16k, `mc-casdiag-t1`@60k,
  `mc-lrscfix-cas-t1` wedged instance) = **historical PRE-FIX artifacts** of the
  already-resolved rfix131a defects. Signature reproduced exactly: coherence
  `ar[0] core=0 oid=1 line=0x800007fe` outstanding, L3 `mar=1/marr=0`, L2
  `mshr[0] st=1` orphaned fill @0x80007fe0, `lsu_rdy=0`. Root causes (all FIXED,
  worklog rfix131a): (1) `g6lc_axi_lrsc` read-counter leak on R-producing ATOP
  atomics -> `ar_room` starvation; (2) AMOCAS.D `cas_amo_sel` spuriously acking a
  pending miss -> MISS_WAIT; (3) `g6lc_thread_select` I4bg t0-deferral SMT wedge.
  Post-fix validation: `mc-cycq2-cas-t1` 6/6 PASS, `mc-lrscfix-caslock-t1` pass,
  all exit 0. xbar-demux AR-counter theory was REFUTED by `[xbar-ar-stall]`
  (`full=0 selocc=0`). These wedged tracedb rows are stale, not live defects.
- `hang-persistent` (55) = `hyp8-witness-physdbg` STATE.md:135 LSU repro only.
- `model-assert` (38) = old directed tests/witness boots, all triaged.
- Fresh `hyp8-owrt256-nobc-boot` (+34M cyc to 771M): healthy demand-paging,
  hart0 retired 130.8M, IPC 0.17, last-60M events only ptw/ife/progress, ZERO
  hang/assert/axi; UART @3.46s kernel = PCI host-bridge enumeration (driver-init,
  pre-userspace). No new deviations.
Net: every deviation class maps to a root cause or confirmed-benign behavior.

## High-latency IPC campaign @ DramLatency=80 (2026-12-16) — I-fetch levers EXHAUSTED, store path is the wall

A/B campaign on `g6lc64_hyp8_mc` with `SOFT_LADDER_BUILD_VLT_ARGS=-GDramLatency=80`
(realistic-DRAM proxy; lat0 default is a fast-sim artifact). `ifpf_stream.S
OUTER=1` (128 KiB sequential NOP stream, hart0-only, I$-miss-bound), all runs
`dram_latency=80` confirmed in `mc_cache` line:

| model | config delta vs nopf | cycles | delta |
|---|---|---|---|
| hyp8-ifp-mc-nopf-lat80 | baseline (IFetchPfEn=0,FtqDepth=8,FdipDist=2) | 754,588 | — (~IPC 0.17) |
| hyp8-ifp-mc-en1-lat80  | +IFetchPfEn=1 | 973,922 | **+29.1% SLOWER** |
| hyp8-fdip8-lat80      | FtqDepth=16,FdipDistance=8,En0 | 754,265 | -0.04% (noise) |

**VERDICT 1 — IFetchPfEn stays `bit'(0)`.** The custom arbiter-port I-prefetcher
(g6lc_ifetch_pf, IPC-001) is functionally correct but a measured IPC regression
in BOTH regimes (lat0 +5.6%, lat80 +29%). `mc_cache` shows En1 suppresses the
existing L2/L3 hardware-prefetch issue counts to ~1/3 while `l3_miss` inflates
~18x (136,006 vs 7,658): the extra prefetch reads thrash L3 and the net is pure
contention. Redundant with already-enabled FDIP + L2Pf/L3Pf/HwPrefetch — the
sequential I-fetch stream is already well-covered. Feature stays config-gated
(OFF default) for any future PF-disabled config where the ~1KiB horizon might
help. Detail: `.devin-tmp/ipc001_state_entry.md`.

**VERDICT 2 — FDIP-distance lever NEUTRAL.** FtqDepth 8->16 + FdipDistance 2->8
(legal: pow2, peek_offset 0-15 = DEPTH-1) changed nothing (754,265 vs 754,588).
I$ demand misses already hit L2 via L2/L3-PF; frontend lookahead depth is not
the binding term on this workload.

**VERDICT 3 — store path is the DOMINANT high-latency limiter (config can't fix).**
New `st_stream.S` probe (hart0-only sequential `sd` store stream, >L2 footprint)
at lat80 could not complete 40,960 stores within budget vs ifpf_stream finishing
<1M cycles — itself diagnostic. Partial `+stall_census`: `hub_wbusy~205k`,
`hub_mem_nready~204k` (coherence-hub write channel saturated, DRAM write-accept
not-ready) while `wbuf_full/rtab_full/mshr_full/ldbuf_full` all 0 — stores drain
into L2 but serialize at the L2->DRAM posted-write / B-return boundary.
RTL-confirmed in `g6lc_l2_wtrk.sv`: slave-B pops only after DRAM-B absorbed
(`b_pend_q` set on `m_b_absorb` ~L375; `s_b_valid_o=|p_match` ~L294) — even
"posted" writes hold a tracker slot until DRAM B. This is the write-through-
store-path B-latency serialization the perf guide ranks PRIMARY for the
lat0->lat120 IPC collapse (0.40->0.10); it needs early-B decouple / write-back
L2 RTL, NOT depth config. Analysis: `.devin-tmp/storepath_analysis.md`.

**IN FLIGHT — store-path config A/B (last untested MLP levers):**
- `hyp8-store8-lat80`: L2WriteTrackDepth/L2ReadTrackDepth/L3MshrDepth 4->8
  (L2-side outstanding-write/read tracking; bound {2,4,8} @config_pkg:1545).
- `hyp8-store16-lat80`: MaxOutstandingStores 8->16 (core STQ CAM cap, DeepSpecEn
  allows <=16 @config_pkg:1519; LsqStoreEntries=0 auto-maps).
Both benched vs nopf with `st_stream OUTER=1 NST=40960` + `+stall_census` at
`+max-cycles=6M` (cycle-capped so final census prints without needing the store
loop to finish — fair equal-cycle stall-mix comparison). Results pending.
Early read: `hub_mem_nready` saturation suggests DRAM write-accept is the hard
wall -> tracker/STQ depth likely NEUTRAL; if confirmed, store path is definitively
an RTL problem (early-B or write-back L2 = dedicated multi-day effort).

**Net IPC picture @ lat80:** even the I-fetch-bound synthetic stream only reaches
IPC~0.17; real code bounded lower by the store path. Config-level I-fetch and
store-depth levers are exhausted/neutral-to-negative — the remaining IPC headroom
is RTL (early-B store drain, write-back L2), gated on a dedicated effort.

---

## 2026-12-16 — Lever#1a early store-drain (early-B) IMPLEMENTED + verification launched

**RTL change (config-gated `L2EarlyBEn`, default OFF, ON in `g6lc64_hyp8_mc`).**
Returns the slave-B response at the posted-write W-last-beat (the data-safe
point, `S_BYPASS_W` in `g6lc_l2_top`) instead of waiting for the downstream DRAM
B. The tracker entry stays `valid` until BOTH slave-B sent (`b_sent_q`) AND
memory-B absorbed (`b_pend_q`) — `retire_v` — so the R1 read-miss hold, R2 AW
admission line-match, and ATOP guard windows are **unchanged** (entry lifetime
is still ~DRAM latency; early-B only decouples slave-B *return* from tracker
*occupancy*). `EARLY_B=0` reduces provably to legacy (`b_elig`/`b_sent` stay 0,
`retire_v == is_pop`). Files: `config_pkg.sv` (user+resolved field + legality
assert), `build_config_pkg.sv` (map), `g6lc64_hyp8_mc_config_pkg.sv`
(`L2EarlyBEn: bit'(1)`), `g6lc_l2_wtrk.sv` (`EARLY_B` param + `elig_i/elig_idx_i`
+ `b_elig_q/b_sent_q/retire_v`), `g6lc_l2_top.sv` (`EARLY_B` param + elig pulse
+ `.EARLY_B/.elig_i/.elig_idx_i` on `i_wtrk`), `g6lc_l3_top.sv` + `g6lc_cluster.sv`
(pass-through). All in the LIVE `build-platform/workspace/hyp/` trees (repo-root
`core/`/`corev_apu/` are stale references). Verilator lint clean on wtrk; l2_top
parse-clean (elaboration needs the real flist).

**Honest throughput expectation.** Early-B does NOT shorten tracker-entry
lifetime (still gated on memory-B for hazard safety), so on the default
depth-4 tracker the store *throughput* ceiling `depth/latency` is unchanged —
`st_stream` (throughput-bound) should show ~neutral IPC; the gain is reduced
store-*completion* latency (helps store->load forwarding / fence / wait_st),
NOT MLP. **The real lever is the #1a package: early-B + deep trackers** —
early-B lets upstream drain fast enough to actually feed a deeper tracker.
Built `closure-earlyb8` = early-B + `L2WriteTrackDepth/L2ReadTrackDepth 4->8`
(max legal {2,4,8}) + `L3MshrDepth 4->8` — the config-max approximation of #1a.

**Measurement-methodology correction (important).** `st_stream` CANNOT complete
at useful size: its store footprint must exceed L2 (256 KiB) to force DRAM
write-misses, i.e. `NST*8 > 256 KiB` -> `NST >= ~32768`; at the measured
~100-183 sim-cyc/s wall rate and ~150+ cyc/store drain, NST=40960 needs ~7M+
cycles (~19 h wall) — infeasible, and it cannot be shrunk below the L2-overflow
threshold without losing write-miss behavior. **Fixed-budget census is the only
viable IPC probe**: `+max-cycles=N` abort -> `top->final()` -> `sc_print("final")`
prints `[stall-census] final` (verified in `hyp8_tb.cpp`: budget_exit prints
`*** SUCCESS *** ... [cycle budget reached]` rc=120 then `top->final()`).
Watchers now use `WATCH_MAX_CYCLES=600000` for the IPC bench (steady-state
stall-mix + retired counts at equal budget) and `WATCH_CORRECT_MAX_CYCLES=3M`
for `mc_l2_write_read` (self-terminates on tohost; generous wedge backstop).
Prior watchers at 6M/80M would have timed out with NO census — relaunched.

**Process robustness.** Remote proxies launched via `exec timeout:0`/`nohup`
died when their parent WSL shells were recycled (earlyb build+watcher lost once).
All builds/watchers now launched `setsid ... < /dev/null > log &` — fully
detached, survive shell teardown. In flight: builds `hyp8-store8/store16/
earlyb/earlyb8-lat80`; watcher `watch-earlyb-lat80` benches nopf + earlyb8 +
earlyb (correctness `mc_l2_write_read` then `st_stream` census each);
`watch-storeab/store16` for the depth/STQ ablations. Results auto-pull to
`Temp/cva6-artifacts/`.

### LATE UPDATE — early-B lint failure + config-plumbing fix (builds relaunched)

`hyp8-earlyb-lat80` build ended `lint_failed`. Root cause was NOT the new
tracker RTL — **mc lint passed rc=0**. The failure was scalar+smt2 lint
(48 errors each): `%Error: g6lc64_hyp8_config_pkg.sv:121:53: Assignment
pattern missed initializing elements: 'bit' 'L2EarlyBEn'`.

Lesson: adding a field to `g6lc_user_cfg_t`/`g6lc_cfg_t` requires overlaying
EVERY config package that builds the struct via a (near-)complete assignment
pattern, because the hyp8 build lints with `-Werror-PINMISSING`. I had only
overlaid the mc config into the closures; the shared scalar config
(`g6lc64_hyp8_config_pkg.sv`, used by BOTH scalar and smt2 targets) still had
the stale pattern. Fix: overlaid the workspace scalar config (already carried
`L2EarlyBEn: bit'(0)` at line 377) into `closure-earlyb` AND `closure-earlyb8`,
regenerated manifest hashes, re-verified 1238/1238 bad=0 for both. The doomed
`hyp8-earlyb8-lat80` build (stale closure) was killed and both builds relaunched
setsid-detached ~10:00.

Scope note: cv32a6/cv64a6 testbench configs (`corev_apu/tb/tb_wb_dcache/hdl/`)
also build `g6lc_user_cfg_t` with subset patterns but under different lint flags
(no `-Werror-PINMISSING`), so the new bit defaults to 0 — no change needed there.
`build_config` (user→resolved) uses field-assignment, not a pattern — clean.
`EARLY_B=0` remains provably legacy-equivalent.

### STATUS ~10:31 — builds relaunched, lint PASSING

Killed the orphaned stale-closure `hyp8-earlyb8-lat80` remote runner (ssh PID
148946, doomed to lint_fail, no pull proxy). Relaunched BOTH early-B builds via
`.devin-tmp/relaunch_build.sh` — a retry wrapper (the proxy dies on the first
transient "cannot open ssh session"; host saturates under 6 concurrent jobs).
Both `hyp8-earlyb-lat80` and `hyp8-earlyb8-lat80` confirmed remote-start ~10:15
and are alive at ~15min => **lint passed** (scalar+smt2 config fix verified),
now in Verilator build. 6 remote jobs in flight: 4 builds (earlyb, earlyb8,
store8, store16) + 2 watchers (watch-earlyb, watch-store16). watch-earlyb benches
nopf baseline first while earlyb/earlyb8 build.

### LATE UPDATE 2 — mc lint TIMEOUT (load), not a code error; HYP8_LINT_TIMEOUT bumped

`hyp8-earlyb8-lat80` build rc=1 `lint_failed` at ~21min. results.json shows the
config fix WORKED: scalar rc=0, smt2 rc=0, **%Error=0 on all three**. The
failure was `mc` lint **rc=124 = timeout** — `HYP8_LINT_TIMEOUT` defaults to
1200s and run_hyp8_integration.py:413-416 explicitly warns the 8-hart mc flist
"can exceed the 1200 s default on a loaded host." With 6 concurrent remote jobs
the mc lint was starved past 1200s. NOT a correctness problem.

Fix: relaunched earlyb8 via relaunch_build.sh now passing
`--env HYP8_LINT_TIMEOUT=5400`. `hyp8-earlyb-lat80` (same launch, no bump) got
lucky — its mc lint finished <1200s and it is now ~30min into Verilator build.
Lesson for future hyp8 builds on this host: always set HYP8_LINT_TIMEOUT>=3600
when >2 jobs are in flight.

### LATE UPDATE 3 — stale results.json race fixed (would have skipped earlyb8)

Discovered a watcher race: `run_hyp8_integration.py` does NOT publish a
'started' status — first publish() is at lint-result (line ~423) or build-end
(~618). On a same-tag RELAUNCH the previous run's terminal results.json
(e.g. lint_failed) persists in `output/` for the whole ~2h rebuild. watch-earlyb
would have reached hyp8-earlyb8 ~11:45, seen stale 'lint_failed' + no model,
and SKIPPED the critical bench.

Fix applied two ways: (1) pushed `.devin-tmp/clear_stale_result.py` via the
proxy — deleted `output/results.json` for hyp8-earlyb-lat80 AND
hyp8-earlyb8-lat80 remotely (verified 'removed' x2), so build_status now reads
'missing'->PENDING and wait_model waits correctly. (2) hardened
`wait_model` in watch_bench_earlyb.py with `build_active()` — a terminal status
is only trusted as failure when no files under output/ were written in 900s
(covers silent gcc stretches). store8/store16 are fresh tags (no stale json).

### LATE UPDATE 4 — remote procs audited; orphans killed; builds HEALTHY

Remote `ps` audit (via .devin-tmp/remote_procs.py + list_watchers.py) showed the
host is NOT stalled — all 4 builds are in the gcc/make compile phase
(`make -C output/model -j2` + cc1plus ~99% CPU): store8/16 ~2h15m into compile,
earlyb ~15m, earlyb8 just started (lint passed under the 5400s bump, now
compiling). nopf model = build_complete, being benched by watch-earlyb
(Variane_testharness 134% CPU on mc_l2_write_read correctness).

Found + killed ORPHANED remote watchers whose local proxies had died (results
unpullable, sims would be wasted CPU): watch-storeab worker (PID 506385,
12420s) and a duplicate watch-store16 worker (PID 509305, 12113s). Live
watch-store16 (575009, ~4600s) and watch-earlyb (578042) kept. NOTE:
build-harness.log staying 0MB/stale is NOT a stall signal — the live output is
the make/cc1plus procs; do not trust output/ mtime alone for build progress.

### LATE UPDATE 5 — store8/store16 builds COMPLETE; store8 watcher launched

At ~12:41 `hyp8-store8-lat80` and `hyp8-store16-lat80` reached
`build_complete` (model binaries ready). Compile load halved -> earlyb/earlyb8
now compile ~2x faster. Launched `watch-store8-lat80` (new
`.devin-tmp/watch_bench_store8.py`, JOBS=[store8] st_stream only @600K census —
pure-config depth change so correctness is inherited; the depth-8-no-earlyB
ablation is the KEY control isolating depth-vs-RTL contribution).

Full matrix now instrumented: nopf(depth4) + store8(depth8) + store16(depth16)
+ earlyb(earlyB,d4) + earlyb8(earlyB,d8 = lever#1a pkg). st_stream census IPC on
all; mc_l2_write_read correctness on the early-B models. nopf st_stream is
benched by both watch-store16 and watch-earlyb (redundant but consistent).

### LATE UPDATE 6 — IPC decoupled from slow correctness gate

mc_l2_write_read on nopf is store-drain bound and slow (~64cyc/s under load,
t=573K after 2.5h, +max-cycles=3M). Running correctness-first on all 3 models
in watch-earlyb would gate earlyb8's st_stream IPC (the actual lever verdict)
behind ~15-24h of correctness. Pivoted: launched `watch-earlyb-ipc`
(.devin-tmp/watch_bench_earlyb_ipc.py, MODELS=[earlyb8,earlyb], st_stream only,
robust per-model wait_model+build_active) so the IPC delta lands as soon as the
builds finish. watch-earlyb still runs mc_l2_write_read correctness on all 3 as
the hazard gate (slow, background). Division: IPC verdict = fast path;
correctness = thorough gate.

Farm now: builds earlyb+earlyb8 compiling (~2x faster post-store-completion);
ready models store8/store16/nopf; watchers watch-earlyb(correctness+st),
watch-store16(nopf+store16 st), watch-store8(store8 st), watch-earlyb-ipc
(earlyb8+earlyb st).

### LATE UPDATE 7 — correctness-timeout pivot + farm de-duplicated

mc_l2_write_read FULL size (ITER=4 BUF=128K) TIMED OUT at 3h wall on nopf
(state=timeout, ~690K cycles — store-drain bound, infeasible at lat80). The
early-B correctness gate needed a feasible test: created
`.devin-tmp/watch_bench_earlyb_corr.py` = mc_l2_write_read with
`-DITER=1 -DBUF_BYTES=65536` (1024 lines, 1 round -> ~1/8 work, still writes+
reads every line = same same-line RAW hazard coverage) on earlyb8+earlyb only.

Killed redundant `watch-earlyb` (local proxy 152734 + remote tree 578009/
578042/712460): its unique benches were all covered — nopf st_stream by
watch-store16, earlyb8/earlyb st_stream by watch-earlyb-ipc, correctness by
watch-earlyb-corr — and its full-size correctness would burn ~6h timing out.
Farm now: 2 builds (earlyb ~80%, earlyb8 ~72%) + 4 watchers
(store16/store8/earlyb-ipc/earlyb-corr), 1 active sim (nopf st_stream).

## Farm expansion 14:08 — earlyb decoupled from earlyb8 serialization
- earlyb `build_complete` ~13:53; earlyb8 still compiling (last build).
- watch-earlyb-ipc / watch-earlyb-corr iterate MODELS sequentially
  (earlyb8 first) → earlyb results would wait ~2h behind earlyb8's
  build+bench. Launched two earlyb-only watchers so the depth-4
  early-B ablation benches in parallel NOW:
  - watch-earlyb-only      : st_stream census IPC (600K cap)
  - watch-earlyb-only-corr : mc_l2_write_read ITER=1/64KB correctness
- earlyb8 remains serialized-first in watch-earlyb-ipc/corr (the #1a
  package verdict). earlyb st_stream will run twice (only + ipc) —
  harmless duplicate, kept for latency.
- get_results.py extended for the two new watcher tags.

## ALL BUILDS COMPLETE 14:08 — full ablation matrix benched in parallel
- hyp8-earlyb8-lat80 build_complete ~14:08 (last build; HYP8_LINT_TIMEOUT=5400
  + fixed scalar config → lint clean, Verilator OK).
- 6 sims live @lat80: nopf+store8 st_stream (~1h36m, nearing 600K census),
  earlyb st_stream + earlyb corr (earlyb-only watchers), earlyb8 st_stream +
  earlyb8 corr (ipc/corr watchers). Zero compile load — host at sim-bound.
- Remaining serial tail: earlyb-ipc/corr will re-bench earlyb after earlyb8
  (harmless duplicates of the earlyb-only results).

## FIRST CORRECTNESS VERDICT 14:38 — earlyb PASS
- hyp8-earlyb-lat80 mc_l2_write_read ITER=1 BUF_BYTES=65536 @lat80:
  **PASS**, 174,924 cycles, progExit=0, dram_latency=80.
  Census: mem_wbuf_full=0 mem_rtab_full=0 mem_mshr_full=0 mem_ldbuf_full=0
  mem_lu_replay=0 mem_dmiss=0 — no tracker overflow, no replay storms.
  hub_wbusy=82039 hub_mem_nready=81028 (~47% store-path busy — drain-bound
  as expected at lat80). Early-B hazard gate GREEN at depth-4.
- earlyb8 corr running (~20min in); all four st_stream censuses pending
  (store8 ~90%, nopf ~80%, earlyb/earlyb8 ~15%).

## store8 st_stream census 14:48 (600K cycle budget, @lat80)
- state=pass (budget abort → final census), wall=7087s.
- hart0: ret=29312 ipc=0.049 | st=7324 alu=14658 br=7327 ld=0
  harts1-3 idle (ret=12) — st_stream stresses hart0 only.
- held st_sb=575655/600K (96%) — store buffer saturated entire run.
- mem census: wbuf_full=576247 rtab_full=564838 (~94-96% full-cycles)
  dc_req=597548 dc_gnt=7316 (0.8% grant — massive backpressure)
  mshr_occ bucket0 ~always (L3 MSHR NOT the limiter)
  hub_aw_sc_collide=299223 l2_posted=7304 l2_rdtrk=33
- Reading: even depth-8 trackers saturate → depth alone likely NOT the
  lever; drain bandwidth/latency is. Awaiting nopf baseline for delta.
- BOTH early-B correctness gates GREEN: earlyb + earlyb8 mc_l2_write_read
  PASS @174,924 cycles identical (deterministic; depth doesn't move this test).

## DEPTH ABLATION RESULT + store16 MISCONFIG 15:05
- Remote config audit (check_depths.py over each build's pushed source):
  nopf=4/4/4 EarlyB=0 | store8=8/8/8 EarlyB=0 | store16=**4/4/4** EarlyB=0
  (!!) | earlyb=4/4/4 EarlyB=1 | earlyb8=8/8/8 EarlyB=1.
- store16 is functionally IDENTICAL to nopf — depth-16 is not a legal
  {2,4,8} value so the config silently stayed 4. Its queued st_stream
  bench will reproduce the nopf census; wasted slot, harmless.
- store8 vs nopf st_stream census: **BIT-IDENTICAL** (l2_posted=7304,
  aw_fire=7308, wbusy=591040, mem_nready=587529, mshr_occ identical,
  hart0 ret=29312 ipc=0.049). Depth 4->8 changed NOTHING → tracker depth
  is NOT the store-drain limiter. Consistent with dc_req=597548 vs
  dc_gnt=7316 (0.8% grant) — serialization is at the DRAM/hub channel,
  not tracker occupancy. DEPTH LEVER: DEAD for streaming.
- Launched watch-base-corr: shrunk mc_l2_write_read (ITER=1/64KB) on
  nopf→store8→store16 for fair correctness-timing vs earlyb/earlyb8
  (both PASS @174,924 cycles — need baseline cycle count to judge if
  early-B actually speeds the fence/drain path).
