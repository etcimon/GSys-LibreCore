# G6LC CAN controller architecture

`g6lc_can` is the first-party LibreCore CAN 2.0B controller. It is designed for
vehicle-class multi-node buses: the isolated verification contexts reproduce the
behavioral shape of an automobile CAN segment â€” several ECU-class nodes sharing
one wired-AND medium, mixed-period cyclic traffic, priority arbitration,
bit-level fault injection, error confinement and bus-off recovery.

## 1. Stock-driver constraint (design driver)

The controller must operate on common platforms **without a custom driver**.
That constraint fixes the host-visible ABI before any RTL decision:

* The register interface is **NXP SJA1000 PeliCAN-compatible**. Linux carries
  the in-tree `drivers/net/can/sja1000/` stack (platform driver, xilinx variant,
  memory-mapped integration via `reg-shift`), and the devicetree binding
  `nxp,sja1000` is stock. SocketCAN then exposes the bus as a standard `can0`
  network interface with no out-of-tree code.
* Protocol behavior is ISO 11898-1 CAN 2.0B (standard + extended frames, RTR,
  error frames, confinement). CAN FD is explicitly out of scope for this
  iteration; the SJA1000 ABI has no FD encoding and the stock-driver constraint
  is satisfied without it.
* Anything the SJA1000 ABI cannot express (diagnostics, fifo depth, self-test
  loopback beyond PeliCAN self-reception) must live in a separate, optional
  window that stock operation never depends on â€” the same personality-split
  pattern as the network controller's legacy/virtio/native split
  (`g6lc-embedded-network-controller.md` Â§2).

Consequences for the datapath: PeliCAN is byte-oriented with a single transmit
buffer object and a release-receive-buffer command, so a depth-1 transmit
object and a shallow receive fifo behind the PeliCAN window are ABI-faithful
rather than a limitation. Deeper message-object RAM can sit underneath the same
window later without driver-visible change.

## 2. Module decomposition (mirrors the hyp8-net layout)

One leaf per function, crisp registered contracts, verification at the leaf
level before integration â€” the same layout discipline as `corev_apu/net/`:

```
corev_apu/can/
  g6lc_can_pkg.sv      shared types, can_frame_t, the can_crc15_next pure function
  g6lc_can_crc.sv      CRC15 leaf (unit-testable; wraps the pkg function)
  g6lc_can_btl.sv      bit timing: tq prescaler, phase counter, sample register
  g6lc_can_tx.sv       transmit bit-stream machine (index-based serializer)
  g6lc_can_rx.sv       receive bit-stream machine (index-based parser)
  g6lc_can_err.sv      error confinement: signaling sequencer, TEC/REC, bus-off
  g6lc_can_filter.sv   acceptance filter leaf (code/mask)
  g6lc_can_fifo.sv     small synchronous frame fifo
  g6lc_can_regs.sv     register core (PeliCAN window + fifo + irq aggregation)
  g6lc_can.sv          top: leaf wiring + physical bus composition
verif/tb/can/          isolated benches, one per behavioral context
```

Execution-path contract, in one direction only:

```
btl --(slot_valid, slot_bit)--> tx, rx, err      (one strobe per bit time)
tx/rx --error event pulses-----> err
err --teardown, flag pull------> tx, rx, bus
tx object / rx frames <--------> regs <---------- host
tx drive | rx ack | err flag --> wired-AND --> can_tx_o
```

The only combinational path crossing the bus wire is broken by the bit-timing
sample register; every machine consumes a *registered* sample. This is the
same "no comb loops through the medium" rule the net subsystem applies at its
PCS/PMA boundary.

## 3. The slot model (central architectural decision)

Both bit-stream machines are **slot-based**: they advance exactly once per bit
time, at the sample point. The transmit output for the following bit is
registered in the same clock edge that processes the current sample.

Why this is sound: every node in the isolated contexts shares one time base,
so an output refreshed just after the sample point settles long before the
next sample point â€” the wire behavior is indistinguishable from
boundary-aligned transmission, while the machine structure collapses to
"evaluate the ending bit, then advance". The alternative (separate transmit
and sampling phase machinery) doubles the state space for zero behavioral
difference in the validation contexts.

Why it is documented rather than hidden: production asynchronous operation
(nodes on independent oscillators) requires two refinements, both localized in
`g6lc_can_btl`/`g6lc_can_tx` without touching the slot contract:

1. SJW-limited phase-error resynchronization replaces the simplified hard
   sync. Hard sync is already restricted to the idle SOF edge exactly per
   spec â€” an in-frame self-transmitted edge otherwise corrupts the sample
   phase (found in bench debug, fixed in the leaf).
2. Transmit transitions move from post-sample-point to the bit boundary,
   which requires one slot of content lookahead in the serializer.

### 3.1 Index-based serialization

Inside both machines, the frame position is a **bit index**, not a field FSM:
bit 0 is the SOF, and every structural property â€” field membership, stuff
region, arbitration window, ACK slot, end-of-frame â€” is a pure combinational
decode of the index and the frame geometry (`crc0`, `arb_end`, `ack_idx`,
`eof_end`), computed once at frame start (tx) or at DLC completion (rx). The
transmitter and receiver use *identical* index arithmetic, so the serializer
and parser cannot drift apart â€” the classic field-FSM off-by-one class is
eliminated by construction.

Frame geometry equations (standard frames; extended add 20 to the fixed
offsets): data starts at index 19 (39 extended), `crc0 = 19 + 8*min(dlc,8)`,
`ack_idx = crc0 + 16`, `eof_end = crc0 + 25`, arbitration ends at index 12
(32 extended).

### 3.2 CRC feed timing

CRC15 folds bit-by-bit as content transmits, but the fold uses the
*post-update local* inside the slot process: at the data/CRC boundary the
final data bit's contribution must already be inside the value the first CRC
bit is computed from. Feeding through a registered leaf output instead would
miss exactly one bit â€” the canonical integration bug for this architecture.
The pure function `can_crc15_next` in the package is the single source of
truth; the standalone leaf wraps it so unit tests validate exactly what the
machines execute.

## 4. Error confinement

`g6lc_can_err` implements the simplified standard rule set (the one most open
controllers implement): transmitter error TEC += 8, receiver error REC += 1,
success decrements the matching counter, passive at >= 128, bus-off at TEC
>= 256, recovery on 128 groups of 11 recessive bits. Documented
simplifications: receiver +8 dominant-in-flag penalty folded into +1; passive
echo counting approximated by the recessive-run delimiter rule; overload
frames tolerated but never generated.

Arbitration loss is *not* an error and never touches the counters â€” the losing
transmitter aborts, the receiver in the same node simply keeps parsing the
winner's frame, and the controller re-presents the loser after the bus frees.
This is the behavior vehicle traffic validation depends on: priority inversion
without frame loss.

## 5. Isolated validation contexts (`verif/tb/can/`)

Each bench reproduces one vehicle-bus behavioral context; all are
simulator-native (iverilog/verilator) with no external tooling:

| bench | context |
|---|---|
| `tb_g6lc_can_crc` | CRC15 leaf vectors, independent bit-model oracle |
| `tb_g6lc_can_loopback` | self-test path end-to-end (PeliCAN STM analog) |
| `tb_g6lc_can_bus` | two-node wired-AND bus, both directions, std+ext+RTR |
| `tb_g6lc_can_arb` | simultaneous transmission, priority order, no frame loss |
| `tb_g6lc_can_err` | bit-flip injection -> error frame -> retransmission; bus-off and 128x11 recovery |
| `tb_g6lc_can_vehicle` | multi-ECU cyclic traffic: engine/ABS/body nodes at scaled bit rate, priority audit, bus-load measurement |

The physical bus model is one wired-AND node in the bench plus a programmable
fault injector (force dominant/recessive for a chosen bit window), which is
what makes error-frame and bus-off validation possible without a real
transceiver.

## 6. Status

RTL compiles (iverilog 11). Loopback bench is in active debug: slot-level
tracing shows correct serialization and lockstep rx parsing through the first
data bytes, with a CRC-field-time divergence under investigation (frame
geometry resolution and stuff-slot index accounting are the suspect paths).
Do not treat the controller as functional until the bench matrix in Â§5 is
green end-to-end.

## Validation state (isolated benches, iverilog, gating in run-can-ci.sh)

- **tb_g6lc_can_loopback** — PASS: std/ext/rtr frames through the PeliCAN
  byte ABI in self-test mode.
- **tb_g6lc_can_bus** — PASS: two-node wired-AND segment, ACK path and
  cross-node reception.
- **tb_g6lc_can_arb** — PASS: simultaneous contention, strict priority
  ordering, transparent loser retransmission, reverse-priority audit.
- **tb_g6lc_can_err** — PASS: lone transmitter with no ACK partner (the
  canonical detached-ECU vehicle fault) marches the full ISO 11898-1
  confinement ladder: TEC +8 per retry, error-passive territory, then
  bus-off, strictly ordered, counters frozen at 255.
- **tb_g6lc_can_vehicle** — PASS: four-node segment with powertrain/ABS/
  body ECU cyclic traffic at 53% measured bus load. Zero frame loss,
  perfect per-stream sequence continuity, zero error counters on every
  node under contention — the strict oracle.

### Validation-driven design corrections (in order found)

1. RX content parsing must begin at bit index 1 — index 0 is the SOF
   already consumed by detection; every field otherwise shifts one bit.
2. All bus drives must be boundary-aligned through a bit-start register:
   mid-bit transitions corrupt the sampling of hard-synced receivers.
3. PeliCAN AMR mask bits are inverted (1 = don't-care), and the reset
   filter blocks everything — benches must program it like the driver.
4. Transparent retransmission applies to error aborts as well as
   arbitration loss; without it a node can never climb TEC to bus-off,
   which is precisely how the detached-ECU scenario must behave.
5. The error leaf's transmit/receive attribution must not qualify
   tx_err on tx_active — the tx machine deasserts active on the same
   clock edge as its error pulse, misattributing transmitter errors to
   the receive counter.
6. The transmit start condition must require the just-sampled bus bit
   to be recessive, not merely the rx machine's idle state: at the
   slot_valid ending another node's SOF bit, rx is still in R_IDLE (it
   transitions on that same edge), so the stale idle flag otherwise
   authorizes a start one full bit behind the frame in progress. This
   was the root cause of bit-error accumulation under heavy contention —
   caught only by the vehicle scenario, invisible to every simpler bench.
