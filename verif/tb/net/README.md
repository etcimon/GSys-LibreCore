# Network leaf RTL regression

`run-net-ci.sh` is the fast local regression for the embedded network
controller. It is intentionally self-contained: each test compiles the small
set of RTL modules it exercises, runs the simulation, and requires an explicit
`PASS <testbench>` marker.

Run from the repository root:

```sh
verif/tb/net/run-net-ci.sh
```

Requirements are Icarus Verilog plus, for the DMA/AXI and SRAM-backed benches,
Verilator. Missing Verilator currently skips only the benches guarded by the
runner's `command -v verilator` check; Icarus benches remain mandatory.

## Coverage map

The regression is organized by abstraction layer:

- **primitive arithmetic/data movement**: CRC32, wide CRC32, checksum
  accumulator, RX checksum validator, packet RAM, SRAM FIFO, asynchronous FIFO;
- **MAC and buffering**: narrow/wide TX/RX MACs, MAC loopback, packet-memory
  backpressure/streaming;
- **virtio data path**: TX/RX queues, descriptor chains, checksum insertion and
  validation, virtio-mmio, port, switch, DMA engines, memory arbiters;
- **system bus and native CSR**: AXI slave width/narrow-access behavior and
  native register decode/status/counters;
- **cache coherence sideband**: invalidation join and clock-domain crossing;
- **physical coding sublayers**: GMII, XGMII lane placement and clock
  compensation, 64B/66B codec, scrambler, block lock, BER monitor, gearbox,
  PMA16 serializer/deserializer, serial medium;
- **legacy integration**: `tb_g6lc_net_legacy` covers the legacy MAC aperture,
  buffer/frame emission, RX capture, IRQs, and packet memory contents;
  `tb_g6lc_net_legacy32` covers the architectural 32-bit register-transport
  adapter, including lane translation and suppression of meaningless upper
  control-half writes; `tb_g6lc_net_frame_mux` covers frame-level arbitration
  between the legacy and virtio byte-stream transmitters;
  `tb_g6lc_net_rx_fork` covers independent-backpressure duplication of the
  shared receive wire stream without combinational valid/ready loops;
  `tb_g6lc_net_legacy_system_loopback` composes the legacy registers, legacy
  MAC TX/RX, frame mux, byte loopback, and RX fork in the same shape used by
  the byte-wide endpoint. That integration leaf catches cross-component
  valid/ready deadlocks and transient RX-error drop bugs that the isolated
  leaves cannot see.
- **MMIO transport adaptation**: `tb_g6lc_net_axi_slave32` covers narrow AXI
  register accesses plus aligned 64-bit accesses expanded as two adjacent
  32-bit register accesses. Malformed width/length crossings still complete
  with `SLVERR` rather than hanging the interconnect.

## Adding a bench

1. Name the bench `tb_g6lc_net_<unit-or-composition>.sv`.
2. Keep it self-checking and deterministic. Print exactly one final
   `PASS tb_g6lc_net_<name>` line on success and use distinct fatal messages or
   error counters for failures.
3. Prefer directed stimulus plus protocol monitors over end-to-end equality
   alone. For example, the XGMII loopback checks START placement, legal control
   bytes, TERMINATE placement, and inter-frame-gap distribution in addition to
   payload equality.
4. Add the bench to `run-net-ci.sh` near its abstraction layer, with only the
   RTL dependencies it needs. If it needs SRAM behavior in Icarus, use the
   existing `-DG6LC_NET_SRAM_BEHAVIORAL` pattern.
5. If the bench is a composition of independently validated leaves, state the
   composition in the bench header and make the traffic wait for link training
   where applicable.

Leaf success is necessary but not sufficient for system validation. Full-system
bare-metal, coherence-control, lint, performance, and Linux-probe evidence are
documented in `verif/net/README.md`.
