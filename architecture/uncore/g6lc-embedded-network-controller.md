# G6LC embedded network controller architecture

`g6lc_net` is the first-party LibreCore embedded Ethernet/network subsystem. It occupies the existing SoC Ethernet aperture at `0x3000_0000..0x3000_ffff`; the base address and 64 KiB length do not change.

## 1. Licensing and dependency boundary

All reusable RTL in `corev_apu/net/` is original tier-R LibreCore RTL. The legacy lowRISC implementation, verilog-ethernet, LiteEth, Corundum and Linux driver code are architectural references only and are not copied or vendored. Board-specific SerDes, DDR I/O cells, external PHYs, magnetics and connectors remain outside the reusable digital controller.

## 2. Software personalities

The controller has three cooperating personalities:

1. **Legacy lowRISC compatibility:** preserves the historical CSR/frame-buffer layout at the legacy offsets. This is a compatibility and bring-up shim, not the high-performance path.
2. **Stock virtio-mmio/virtio-net:** one virtio-mmio net device per configured Ethernet port, located in otherwise unused space inside the same aperture. This is the OpenWrt/Linux discovery and DMA path because the pinned kernel contains the stock virtio-net and virtio-mmio drivers.
3. **Native G6LC control/status:** hardware-specific capabilities, counters, diagnostics and future TCP/offload controls. Correct stock virtio operation must not depend on these registers.

## 3. Aperture map

```text
+0x0000..+0x07ff   reserved / legacy-unused
+0x0800..+0x087f   legacy CSR compatibility window
+0x0880..+0x0fff   reserved
+0x1000..+0x1fff   legacy TX frame buffer
+0x4000..+0x7fff   legacy RX frame buffers
+0x8000..+0x8fff   virtio-mmio slots, 0x200 bytes per port
+0x9000..+0xefff   reserved for wide datapath, RSS and offload extensions
+0xf000..+0xffff   native G6LC capability/control/status windows
```

Port `p` uses virtio-mmio base `0x3000_8000 + p*0x200`. An eight-port router configuration occupies `0x8000..0x8fff`. This placement is deliberately above the legacy RX window (`0x4000..0x7fff`) so the two software-visible personalities do not overlap.

### 3.1 Native capability/control/status window

The top 4 KiB of the controller aperture is the first-party G6LC diagnostic personality. It is independent of the stock virtio ABI; Linux/OpenWrt correctness must never depend on it. The currently implemented window is:

```
offset      meaning
+0xf000     magic, 32'h4736_4e54 ("G6NT")
+0xf004     version/geometry: PHY mode, datapath width, port count, version 1
+0xf008     capabilities: virtio, legacy reservation, wide stream, cache invalidation,
            scrambled PCS, PMA16 gearbox, native statistics/control,
            wide-datapath used-completion counters
+0xf00c     per-port link-up bitmask
+0xf010     uniform/default reported speed in Mbit/s
+0xf014     MTU in upper halfword, virtqueue depth in lower halfword
+0xf018/1c  offered virtio device-feature bitmap low/high words
+0xf020/24  base MAC low/high bits and virtio slot stride
+0xf028     native control: bit 0 resets all wire statistics when written as one
+0xf030+p*0x08  port p TX virtio used-ring completion counter
+0xf034+p*0x08  port p RX virtio used-ring completion counter
+0xf100+p*0x20+0x00/04  port p TX/RX wire-frame counters
+0xf100+p*0x20+0x08/0c  port p TX wire-byte counter low/high
+0xf100+p*0x20+0x10/14  port p RX wire-byte counter low/high
+0xf100+p*0x20+0x18     port p status: link, hi-BER and sticky PMA16 gearbox events
+0xf100+p*0x20+0x1c     port p reported speed in Mbit/s
```

Writes outside `+0xf028` complete with an error. The statistics are non-invasive wrapping counters in the controller clock domain. TX bytes/frames count acceptance at the controller wire-stream seam; RX bytes/frames count acceptance into the receive MAC. The used-completion counters increment only after the corresponding queue engine has completed its serialized used-ring publication write response, so they represent DMA-visible completion rather than wire-frame arrival. They are available in the wide datapath integration and are reset by the same native statistics-control write. Because these are wire-stream counters, their byte counts include preamble/SFD and FCS octets. Per-port status bit 0 is link-up; bit 1 is synchronized PCS hi-BER level; bits 2/3 are sticky-until-reset PMA16 TX block-FIFO overflow and PMA TX underflow; bits 4/5 are sticky-until-reset PMA RX bit-assembly overflow and RX block-FIFO overflow; bit 6 is sticky-until-reset receive clock-compensation underflow, meaning the elastic block FIFO emptied inside a frame. The short gearbox event pulses are first captured as sticky levels in their native clock domains and then synchronized into the uncore register domain, so domain-crossing cannot miss a pulse. In stream/GMII/raw-XGMII modes the PCS/PMA-specific bits read zero. The initial control surface intentionally covers statistics reset only; port enables, filters, interrupt moderation, diagnostic-reset controls and offload controls must be added only with the corresponding real data-plane behavior rather than as inert register placeholders.

## 4. Interrupt map

- `irq_sources[2]` / PLIC source 3: legacy compatibility interrupt.
- `irq_sources[11+n]` / PLIC source `12+n`: virtio port `n`.

Indices 3-6 are timer interrupts and 7-10 are already assigned to AI/APU/Storamic. The generated devicetree must match this mapping exactly.

## 5. Data-plane architecture

Each port has independent MAC/PCS, CDC, RX and TX queues. Virtio split rings are the initial DMA ABI. TX gathers packet fragments from memory, removes the virtio-net header and emits an Ethernet frame. RX accepts an Ethernet frame, emits the negotiated virtio-net header and payload into guest buffers, writes a used-ring completion and raises the port interrupt subject to virtio event suppression rules.

The legacy personality shares the port-0 MAC layer but preserves the legacy CPU-visible frame-buffer semantics exactly. It does not expose DMA, multi-port or offload capabilities. In the byte-wide endpoint, frame-level arbitration prevents legacy and virtio transmit frames from interleaving; the shared receive wire stream is duplicated through independent backpressure queues so neither consumer can run ahead or create a combinational valid/ready loop. The legacy receive ring contains eight packet slots, and the first byte of every packet must be written using the slot selected for that packet rather than the previous packet's registered slot. Legacy IRQ is PLIC source 3 independently of the per-port virtio IRQs. This compatibility shim is implemented in the byte-wide endpoint; the wide 64-bit endpoint is the production virtio/PCS configuration and does not claim legacy frame-buffer compatibility.

## 6. Physical interfaces

- `NetPhyMode=0` is the system-clock wire-stream seam. `NetDataWidth=8` carries one wire octet per beat for simulation packet reactors, verification harnesses and board-specific PHY/PCS adapters; `NetDataWidth=64` carries one to eight octets in the low valid lanes of each aligned beat for XGMII-style/10G-class adaptation.
- `NetPhyMode=1` instantiates first-party per-port GMII adapters in `g6lc_soc_top`. TX crosses from the uncore clock into the independent per-port GMII TX clock with a gray-pointer CDC FIFO, starts only after a synchronization-covering watermark, and enforces inter-frame gap in the GMII domain. RX captures independent per-port GMII RX data, reconstructs end-of-frame when RX_DV falls, crosses through a maximum-frame-sized CDC FIFO, and reports overflow as a persistent error rather than using overflow as flow control. RX_ER corrupts the affected byte so the MAC FCS check rejects the frame. RGMII DDR I/O cells remain target wrappers.
- `NetPhyMode=2` instantiates the first-party lane-aware XGMII adapters in `g6lc_soc_top` and is legal only with `NetDataWidth=64`. TX/RX have independent per-port clock/reset synchronization, sticky underflow/overflow/protocol-error indications, and CDC buffering sized for an MTU-class RX frame. This mode is the physical wide-MAC seam, not the simulation loopback seam.
- 10G ports require an XGMII-style wide MAC interface and a clean-room 10GBASE-R-style 64b/66b PCS; byte-wide GMII is explicitly illegal for 10G in `check_cfg`. Hard SerDes or an external PHY/optical module is still required.
- No version of the digital controller connects directly to RJ45 magnetics.

## 7. Configuration

A nested G6LC network configuration controls elaboration-time geometry: enable bits, port count, per-port rate/class information, PCS presence, DMA presence, queue counts/depths, FIFO sizes, maximum frame length, datapath width, physical-interface mode and hardware offload capabilities. hyp8 currently exposes `NetNumPorts`, `NetSpeedMbps`, `NetPortSpeedMbps`, `NetPhyMode` and `NetDataWidth`; `g6lc_soc_top` also has `NetPhyMode`/`NetDataWidth` parameters defaulting to the configuration values so FPGA/lint compositions can force the adapter and stream width without editing the core package. Legal widths are 8 and 64, and the 64-bit stream is illegal with byte-oriented GMII. Runtime controls select port enable, filters, queue use, MTU within the generated maximum, interrupt moderation, checksum/TSO/LRO features, RSS/flow steering and TCP/UDP offload modes. Runtime controls never alter hardware geometry.

## 8. Hardware TCP/IP boundary

Checksum, segmentation/reassembly, parsing and connection-aware TCP machinery are implemented in hardware in later phases. Stock virtio-net can expose standards-based checksum/TSO/GRO-style features. It has no standard ABI for complete TCP connection termination; such termination is therefore a native extension and must never be required for correct stock OpenWrt operation.

## 9. Validation gates

The subsystem is integrated into hyp8 only after leaf tests pass for CRC/MAC, legacy compatibility, virtio-mmio state transitions, virtqueue walking, DMA and loopback packet exchange. Full-system acceptance requires probe and netdev evidence from the stock virtio-net driver in a networking-specific OpenWrt boot, not mutation of canonical boot assets.

## 10. Initial hyp8 integration seam

The hyp8 integration exposes `NetNumPorts` virtio-net ports beginning at `0x3000_8000`, with port `n` using PLIC source `12+n` (`irq_sources[11+n]`). `NetNumPorts`, the scalar default `NetSpeedMbps`, and the packed per-port `NetPortSpeedMbps` table are G6LC configuration fields. `NetPortSpeedMbps[port*32 +: 32]` is the rate in Mbit/s for port `port`; a zero entry inherits `NetSpeedMbps`, and `build_config` normalizes inactive entries to zero. The table is intentionally wide enough for later xG rates without changing the packed configuration ABI, but `check_cfg` currently admits only the implemented/validated 100M, 1G, 2.5G and 10G classes. Values above 10G therefore require a future PCS/PMA and timing-closure phase before they may be enabled, rather than being silently exposed as supported hardware. Mixed-rate port maps are currently legal only in `NetPhyMode=0` validation/reactor compositions; physical GMII/XGMII/PCS/PMA compositions must use one uniform rate until per-port PHY-mode/rate adaptation is implemented. Firmware construction accepts the matching `HYP8_NET_PORTS` value and generates one `virtio,mmio` node per port. The register window is attached to the existing `Ethernet` crossbar target, while DMA uses a new dedicated crossbar initiator port rather than sharing the already time-shared AI/Storamic/APU initiator. In the hyp8 simulation harness the byte-stream PHY seam is explicitly looped back through a backpressure-correct reactor so driver transmit frames return through the RX MAC and virtqueue path. The silicon-default endpoint configuration has no implicit loopback or TX sink: each port exports a valid/ready wire-byte stream containing Ethernet octets including preamble/SFD/FCS, and accepts the same stream type for RX. `g6lc_soc_top` exports those streams as `net_phy_*` pins so a board PHY, PCS adapter, or packet reactor must be attached externally.

The hyp8 testharness now joins network DMA-write invalidations onto the shared cluster CMO sideband used by Storamic, so cached CPU copies are invalidated before device-write completion. The synthesizable single-hart SoC wrapper is named `g6lc_soc_top` because `g6lc_soc` is already the memory-map package namespace. That wrapper uses `G6LCCfg.NetNumPorts`/`NetSpeedMbps`/`NetPortSpeedMbps`, maps port interrupts into PLIC sources 12 and upward, and crosses DMA-write invalidation requests into the core clock domain with `g6lc_net_inval_cdc`, a toggle-handshake CDC. Destination acceptance is completion for the WT L1 invalidation input; configurations with an external inclusive cache hierarchy still require the cluster CMO-engine path. The device tree must not claim `dma-coherent` until both read and write coherence behavior are verified end to end; software-visible correctness initially relies on the stock virtio DMA-API synchronization path. The byte-stream loopback reactor is an explicit simulation-only endpoint parameter (`LoopbackEn`), never an implicit silicon data path. virtio feature bits, the device-write invalidation sideband and the base MAC address are composition parameters (`NetDeviceFeatures`, `NetCacheInvalEn`, `NetMacBase`) so silicon integration and validation negative-control builds do not edit leaf RTL; their production defaults remain the negotiated bitmap including SPEED_DUPLEX (`0x800001010001002b`), invalidation enabled, and the locally administered base `02:00:00:00:00:01`. The network config space exposes little-endian speed at device-config offset `0x0c` and full/half duplex at offset `0x10`; advertising bit 63 is required because stock virtio-net only treats those fields as valid after negotiating SPEED_DUPLEX.

### 10.1 GMII implementation checkpoint

The first-party GMII leaf path is implemented and leaf-validated: `g6lc_net_async_fifo` passes randomized asynchronous valid/ready ordering tests, and the looped `g6lc_net_gmii_tx`/`g6lc_net_gmii_rx` pair passes a two-frame asynchronous-clock byte-exact test. The synthesizable SoC wrapper integrates these adapters per configured port when `NetPhyMode=1`, with independent per-port TX/RX clock/reset synchronization. The GMII RX CDC depth in the SoC wrapper holds at least one MTU-class wire frame. This remains a correctness implementation: deep production RX buffering must be replaced or backed by timing-qualified SRAM/flop macros, and the throughput inequality in `architecture/g6lc-network-throughput.md` remains a configuration legality requirement.

### 10.2 Wide MAC correctness foundation

`g6lc_net_xgmii_tx` and `g6lc_net_xgmii_rx` are lane-aware XGMII adaptation leaves. They cross the aligned 64-bit internal wire stream through first-party asynchronous FIFOs, repack frame octets so START is legal in lane 0 or lane 4 of the two-column XGMII representation, convert the first preamble octet to/from START, insert and consume TERMINATE/IDLE control lanes, realign received frames back to the internal per-frame beat format, and expose sticky underflow/overflow/protocol-error indications. TX implements the IEEE deficit-idle-count table rather than a fixed whole-beat gap. The directed TX64 -> XGMII TX -> XGMII RX -> RX64 loopback primes the store-and-forward MAC so frames are genuinely back-to-back; it passes the eight-frame DIC-covering length matrix byte-exactly with `starts=8 lane4=4 gaps=7 min=9 max=15 sum=84 errors=0` under both Icarus and Verilator. A directed lane-four RX test also passes. The monitor checks START lane legality, data/control ordering, TERMINATE placement and inter-frame-gap distribution. This is an XGMII implementation milestone, not a complete 10GBASE-R PCS or wire-rate proof.

`g6lc_net_crc32x8`, `g6lc_net_mac_tx64` and `g6lc_net_mac_rx64` are now first-party wide-datapath correctness leaves. The TX framer accepts aligned 64-bit frame beats, computes parallel CRC over payload plus the sequential zero-padding needed to reach 60 octets, stores complete frames before transmission, inserts preamble/FCS, and pipelines following frames through data/metadata FIFOs. The RX checker accepts the aligned wire stream, verifies the Ethernet CRC residue, strips preamble/FCS, preserves padding in the delivered frame, drains FCS-only trailing FIFO beats, and reports length/protocol/FCS errors on the final output beat. Directed tests cover randomized parallel-CRC vectors and a seven-frame TX-to-RX loopback with lengths 14/60/61/64/65/128/256 bytes, randomized output backpressure, and exact lane/SOF/EOF ordering.

The XGMII adapters are now integrated as a `NetPhyMode=2` composition of `g6lc_soc_top`: each wide endpoint port connects through `g6lc_net_xgmii_tx`/`g6lc_net_xgmii_rx` using independent per-port clock-domain crossing. A pinned-toolchain Verilator lint of the complete synthesizable SoC wrapper in the wide XGMII composition completed with zero `%Error`. 64b/66b PCS, gearboxing, SerDes, timing-closure hardening of the lane-sequential repack logic, and per-frame error propagation remain follow-on production work.

The wide correctness leaves are now integrated behind `g6lc_net_virtio_port64` and `g6lc_net_virtio_switch64`: TX uses the wide virtqueue emission mode of `g6lc_net_txq`, passes through `g6lc_net_mac_tx64`, loops or exports the aligned wire stream, returns through `g6lc_net_mac_rx64`, and is captured directly by the wide RX queue interface. `g6lc_net_soc_ep64` wraps that switch for the hyp8 fabric, and `g6lc_soc_top` selects it when `NetDataWidth=64`; the byte endpoint remains the default when `NetDataWidth=8`. The simulation peripherals/testharness use the same width seam, with an explicit top-level composition override for validation. The full synthesizable SoC wrapper has Verilator-linted with zero `%Error` in byte-stream, byte-GMII and wide-stream compositions, and the full simulation harness has Verilator-linted with zero `%Error` in byte and wide endpoint compositions.

This is still an implementation checkpoint, not final production acceptance. The TX64/RX64 frame-data FIFOs now use the two-port `tc_sram` macro boundary with one-beat readahead, small metadata arrays are deliberately retained as shallow flop/register-file storage because synchronous SRAM latency and area are inappropriate at those depths, and asynchronous CDC FIFO storage is isolated behind the replaceable flop-array `g6lc_net_async_fifo_mem` boundary pending timing-qualified implementation-specific macros. The XGMII adapters now implement lane-0/lane-4 starts and deficit idle counting, but their lane-sequential repack/parse cones still require backend timing-closure review and possible pipelining. Production follow-on work includes timing-pipelining the parallel CRC expansion, fusing the TX/RX frame buffers with the queue packet memories rather than adding payload copies, replacing the behavioral CDC storage with timing-qualified macros, adding the 64b/66b PCS/gearbox/SerDes boundary, and propagating XGMII frame errors as a per-frame attribute rather than only sticky protocol-visible loss. Final acceptance still requires a matching regenerated DTB, Linux/OpenWrt `virtio_net` probe evidence, interface enumeration, RX/TX packet evidence through a packet reactor or PHY model, coherent full-system validation in both modes, and performance/offload validation.
