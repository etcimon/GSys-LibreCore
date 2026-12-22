# Uncore outline — DisplayPort / display

**Domain:** display · **Catalog id:** `dp` · **Status:** first-party VESA DP 1.2/1.4 SST
transmitter recorded; isolated Verilator bench only, no board PHY, no booted guest.
**Default-off scanout transmitter plus the AUX/HPD link it trains over** (see
`architecture/uncore/README.md`).

## 1. Intent
Drive a DisplayPort monitor or embedded panel: a framebuffer scanned out over a
DisplayPort SST main link, for a console or GUI at panel bandwidth. Companion to
`hdmi-display.md`; this is the DP path, not a TMDS one.

## 2. Controller (first-party)
- **`corev_apu/dp/`** — authored in-tree, no vendored encoder. The whole link is
  described in `corev_apu/dp/g6lc_dp_pkg.sv` (K-codes, link rates, `dp_lt_mode_e`,
  AUX commands, DPCD addresses, `dp_msa_t`). Modules:
  - `g6lc_dp_8b10b` — ANSI X3.230 8b/10b (5b/6b + 3b/4b) covering all 256 data
    bytes and the 12 valid K-symbols incl. the `D11/13/14.7` / `D17/18/20.7` RD±
    alternate-A7 rules; `sym_o[9:0]={j,h,g,f,i,e,d,c,b,a}` so bit 0 is `a`,
    matching `g6lc_hdmi_ser` LSB-first.
  - `g6lc_dp_scrambler` — VESA DP 1.4 §3.5.1.3 16-bit LFSR `x^16+x^5+x^4+x^3+1`
    (seed `16'hFFFF`), `K28.0` (`DP_K_SR`) reset, 8-step unrolled mask.
  - `g6lc_dp_aux` — native DPCD read/write master (4-byte read / 5-byte write
    reply framing, `DP_AUX_DEFER`/timeout retry) plus the HPD debouncer/IRQ
    detector.
  - `g6lc_dp_link_train` — TPS1→TPS2→ACTIVE sequence over AUX (DPCD
    `LINK_BW_SET`/`LANE_COUNT_SET`/`TRAINING_PATTERN_SET`/`LANE_STATUS`/
    `LANE_ALIGN_STATUS`), with `DP_LT_IDLE/TPS1/TPS2/ACTIVE` mode out.
  - `g6lc_dp_stream` — SST symbol/framing engine: `DP_D10_2`/`DP_D11_6` TPS
    patterns, `BS`+`VB-ID`+`Mvid`+`Maud` blank burst, `BE` blank-end, full MSA
    packet on `vs_i`, and a 16-deep pixel FIFO striped across `active_lanes_i`
    (byte `g`→lane `g%lanes`). Each lane is a `g6lc_dp_scrambler`→`g6lc_dp_8b10b`
    chain; exposes post-8b10b `lane_sym_o`, `lane_k_o`, `lane_byte_o`, `msa_sent_o`.
  - `g6lc_dp_display_top` — the composition top: reuses `g6lc_hdmi_scanout` +
    `g6lc_hdmi_linebuf` (instantiated with `HdmiEn=1'b1` only inside `if (DpEn)`),
    VSync-latched `scanout_i`, 32bpp→RGB565 + 16bpp paths, AXI read master,
    AUX byte PHY + HPD in, `dp_sym_o[NumLanes-1:0][9:0]` + status out.

## 3. Controller vs PHY split (decisive)
- **On-die:** everything in `corev_apu/dp/` — AUX/DPCD engine, link training,
  MSA + SST framing, pixel striping, scrambler, and the 8b/10b encoder. All of it
  is synthesizable register/comb logic at the symbol clock.
- **PHY (off-die / board):** the DP **main-link serializer + lane drivers**
  (the 10-bit symbols are emitted on `dp_sym_o` one per `clk_i`; a board wrapper
  must serialize each lane to the lane bit rate, e.g. FPGA OSERDES/GT or a DP TX
  PHY such as a Parade/IDT part) and the **AUX channel transceiver** (the AUX
  byte seam `aux_tx_*`/`aux_rx_*` is a byte-level PHY contract, not a wired AUX
  PHY). High-speed equalisation, spread-spectrum, and the DP connector +
  ESD/level-shift/re-driver are board concerns.
- **Board:** DP port, AUX HPD/IRQ wiring, and the symbol-clock PLL.

## 4. Integration seam (corev_apu)
- A framebuffer in DRAM read by a display scanout (`g6lc_hdmi_scanout` +
  `g6lc_hdmi_linebuf`, reused verbatim) producing `hs/vs/de/r/g/b`, feeding
  `g6lc_dp_stream`. AXI read master (`ar_*`/`r_*`) into the SoC interconnect;
  AUX byte PHY + HPD into the board AUX block; `dp_sym_o` to the lane serializer.
- Depends on `ddr4-controller.md` for framebuffer bandwidth.

## 5. Config gating & invariants
- Every module takes `parameter bit DpEn = 1'b0`; `DpEn=0` elaborates zero state
  and ties all outputs to `'0` (with an `unused` sink), exactly like the
  `g6lc_hdmi_*` siblings. `DpEn` is independent of `ApuOff`/`ExecEn`/`MatrixEn`.
- Strict `always_ff @(posedge clk_i or negedge rst_ni)` / `always_comb`
  separation; no latches, no sim-only constructs in RTL. Registered outputs at
  the lane boundary (`lane_sym_o`) keep the symbol fanout shallow.
- **Lossless pixel contract:** at `NumLanes=4` the link carries 4 bytes/cycle ≥
  3 bytes/pixel at 1:1 link:pixel clock, so the 16-byte FIFO never overflows at
  the design rate. `emit_px` runs for the whole `de_ext` window — active video
  plus a `DE_TAIL=16`-cycle post-`de` tail — so the FIFO's last line/frame
  bytes drain while the receiver's delayed-`de` window still captures them; no
  stale tail leaks into the next frame. The BLANK burst's three `kin=0`
  secondary bytes (`VB-ID`/`Mvid`/`Maud`) are real secondary data, not pixels.

## 6. Verification + software
- `verif/tb/dp/tb_g6lc_dp_tx.sv` (self-checking, 5 cases) +
  `verif/tb/dp/run-dp-tx.sh`. Remote `ovh_calltorch`, Verilator 5.008:
  - `--lint-only -Wall` on `g6lc_dp_display_top`: **0 errors / 0 warnings** for
    both `-GDpEn=1'b0` and `-GDpEn=1'b1`.
  - `--binary --timing --assert -Wall` build+run: **`PASS tb_g6lc_dp_tx
    cases=5 checks=50 errors=0`**.
- Case coverage: (1) exhaustive 8b/10b round-trip of all 256 data bytes in both
  running-disparity polarities + all 12 K-symbols (bit-exact inverse decode,
  bounded disparity, `kerr` on invalid K); (2) scrambler exact VESA sequence
  `FF 17 C0 14 B2 E7 02 82`, K-symbol passthrough, `K28.0` reset; (3) AUX +
  link-train vs a behavioral DPCD sink with injected `DP_AUX_DEFER` retries →
  TPS1→TPS2→ACTIVE, `link_up`, `active_lanes=4`, `active_rate=HBR`, HPD IRQ;
  (4) `g6lc_dp_display_top` end-to-end (64×16) with AXI framebuffer + DPCD sink
  + 4-lane decode/descramble: link-up, exact MSA fields, `BS`/`VB-ID`/`BE`
  framing counts, **bit-exact RGB recovery of all 1024 pixels**, and the
  VSync-latched 32bpp `B8G8R8X8` flip (`display_event_o` pulse + new base);
  (5) `DpEn=0` zero-cell tie-off.
- Not a board PHY, not STA, not DP compliance/certification, not DSC/MST.

## 7. Scan pointers
First-party `corev_apu/dp/`; the only reused leaf is the HDMI scanout/linebuf.
No vendored scan pointer.
