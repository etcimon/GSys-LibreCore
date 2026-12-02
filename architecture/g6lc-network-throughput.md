# G6LC network throughput-first reasoning style

This document defines the required reasoning discipline for the first-party G6LC embedded network controller. It is a design contract, not a collection of optional optimizations.

## 1. Governing inequality

Every generated configuration must satisfy:

```text
sustained internal bandwidth >= aggregate wire bandwidth x safety margin
```

The comparison must use measured or structurally justified sustained bandwidth, never nominal bus width alone. A 64-bit AXI port does not provide 64 bits of useful payload bandwidth every cycle once burst setup, latency, arbitration, descriptor traffic and memory-system contention are considered.

## 2. Separate rates that must all close

1. **Wire bandwidth:** sum of enabled port rates.
2. **Small-packet rate:** a 10G port can require 14.88 million minimum-size frames per second.
3. **Descriptor rate:** TX and RX descriptor operations plus completion writebacks per packet.
4. **Memory traffic:** payload reads and writes, descriptor reads, used-ring/completion writes, and any control-table accesses.
5. **Host cost:** interrupts, cache maintenance, CPU copying, and driver work. These are part of delivered throughput.
6. **Port concurrency:** independent reset and backpressure must not create cross-port head-of-line blocking.

## 3. RTL rules

- Optimize sustained bytes/cycle rather than peak width.
- Never use overflow or packet drop as normal flow control. Credits and watermarks must apply backpressure before loss.
- Batch descriptors and completions; the performance path must not require per-packet MMIO round trips.
- Avoid payload copies. The legacy lowRISC compatibility path is the only intentional CPU-copy compatibility shim.
- Replicate per-port queues and provide explicit fair arbitration where they share DMA or memory resources.
- Pipeline parser, checksum, CRC and PCS decisions. Do not close a multi-step protocol decision in one long combinational cone.
- Do not create combinational valid/ready loops across AXI, DMA, queue, MAC or CDC boundaries.
- Expose counters for utilization, stalls, drops, malformed frames, FCS errors, PCS errors, descriptor errors and arbitration starvation.
- Measure minimum-size frames and maximum-size frames separately; they stress different parts of the design.

## 4. Clocking and timing discipline

Network ports have independent PHY-side clocks. Every crossing into the SoC clock domain uses explicit CDC FIFOs or synchronizers. Logic in the hyp8 core/uncore clock domain is designed under the same 8-FO4 discipline as the rest of hyp8. The 10G PCS is pipelined as a design input, not repaired after timing failure.

## 5. Performance evidence

A throughput claim requires all of the following:

- payload bits/cycle sustained over a long randomized run;
- minimum-size packets per second per port;
- aggregate multi-port bandwidth;
- descriptor operations per second;
- AXI burst efficiency;
- interrupt rate before and after moderation;
- drop, backpressure and error counters.

Peak theoretical bandwidth alone is not evidence.

## 6. Measured implementation checkpoints

- **Wide virtio port correctness slice, 2026-12-02:** `g6lc_net_virtio_port64` now connects wide TXQ emission directly to `g6lc_net_mac_tx64`, loops the aligned 64-bit wire stream through `g6lc_net_mac_rx64`, and feeds wide RXQ capture. The directed virtio-mmio descriptor/DMA loopback passes end to end. This validates queue/MAC width conversion without byte serialization; it does not yet close DMA pipelining, SRAM buffering, PHY mapping, or multi-port integration.

- **RX DMA write batching and wide capture, 2026-12-02:** the first virtio RX implementation emitted one memory write request per byte. It now batches header/payload bytes up to the next aligned 64-bit strobed write without changing the single-outstanding DMA ordering contract. The directed unaligned 60-byte-frame leaf test requires exactly **10 payload/header write requests** instead of **72** (7.2x fewer payload-write requests; used-ring publication writes are excluded). The RX queue capture interface now accepts aligned beats carrying one to eight valid low lanes, and the same test feeds the 60-byte frame as wide beats. The byte-wide legacy MAC is adapted as one-byte beats for the current integrated port; direct RX64 connection is the next integration step. This is a necessary but not sufficient throughput improvement: descriptor reads and payload writes remain serialized, the capture memory is behavioral rather than SRAM-backed, and burst/pipelined DMA plus TX64/RX64 integration are still required before wire-rate claims.


- **Pipelined read DMA infrastructure, 2026-12-02:** the dedicated wide-endpoint DMA path no longer reuses the time-shared Storamic single-outstanding AXI adapter. `g6lc_net_dma_axi` owns the network crossbar port, pipelines up to eight fixed-ID read requests through an address FIFO, and relies on AXI same-ID ordering rather than response tags. `g6lc_net_dma64`, `g6lc_net_mem_arb` and `g6lc_net_port_mem_arb` now carry small in-order shift/owner FIFOs so consecutive reads can remain outstanding across the exact-length leaf memory protocol. Writes remain read/write ordering barriers and still serialize through AW/W/B plus the device-write invalidation sideband; this preserves used-ring publication and coherence ordering while targeting TX descriptor/payload read latency. Initial directed evidence: `tb_g6lc_net_dma_pipe` accepts four consecutive reads before the first response with correct unaligned response order, and the original single-beat Verilator `tb_g6lc_net_dma_axi` form observed four AR handshakes before the first read response plus a write barrier and write-completion invalidation. Timing impact: only small registered FIFO pointers/counters are added to the DMA boundary; no queue/MAC combinational valid-ready loop or long protocol cone is introduced. This is infrastructure, not the final throughput claim: the TX queue still has to issue payload reads without waiting for every response, writes are not yet bursted, and packet buffering remains behavioral rather than SRAM-backed.
- **Burst-coalesced read DMA, 2026-12-02:** `g6lc_net_dma_axi` now coalesces contiguous queued eight-byte read requests into fixed-ID INCR bursts of up to four beats. A short accumulation window allows one-per-cycle queue-engine requests to form a burst; the window restarts after each issue so continuous traffic does not degenerate into single-beat requests. Burst generation splits at the AXI 4 KiB boundary and preserves exact same-ID response ordering. Directed Verilator evidence in `tb_g6lc_net_dma_axi` shows eight contiguous reads becoming exactly two four-beat AR transactions, a four-request run crossing a 4 KiB boundary becoming two two-beat transactions, multiple bursts outstanding in order, correct read data ordering, and preservation of the write read-drain barrier plus write-completion invalidation. This reduces AR handshake count and burst setup overhead for contiguous descriptor/payload runs, but it is still not a wire-rate claim: writes remain single-beat serialized barriers, descriptor walking is not batched, and frame storage is still behavioral rather than SRAM-backed. Timing impact: burst formation uses registered per-request contiguity bits, a small constant-depth FIFO-head select, and a two-bit accumulation counter at the DMA boundary; it does not extend queue/MAC valid-ready combinational paths or place a chain of 64-bit address comparators in the issue path.

- **Pipelined descriptor-half reads, 2026-12-02:** TXQ and RXQ now issue the two eight-byte halves of each 16-byte virtio descriptor back to back instead of waiting for the first half response before requesting the second. The first half response is captured even when it returns while the second request is still being issued, so the leaf memory protocol does not assume a minimum interconnect latency. Because the halves are contiguous and same-ID ordered, the burst-coalesced AXI adapter can normally emit them as one two-beat INCR burst. The strengthened directed `tb_g6lc_net_txq64` completion point improves from **68 to 58 testbench cycles** for the same unaligned 60-byte frame; compared with the original serialized 117-cycle measurement, the combined payload-read and descriptor-read pipelining slice is about **2.02x faster** at queue level. This remains a directed small-frame measurement, not wire-rate evidence: descriptor chains are still walked one packet at a time, avail-ring polling is not yet pipelined, writes remain serialized barriers, and packet storage remains behavioral rather than SRAM-backed. Timing impact: only one response-capture flag is added to each queue engine; request/response ordering logic is unchanged and no new combinational memory-arbitration path is introduced.

- **Speculative avail-entry pipelining, 2026-12-02:** TXQ and RXQ now issue the avail-index read and the current avail-ring entry read back to back. The entry read is speculative because the index may not have advanced; it is discarded after the in-order index response says no work is available. This is memory-safe because reads have no side effects, and it preserves correct behavior for minimum-latency leaf memories by capturing an early index response while the entry request is still issuing. The directed `tb_g6lc_net_txq64` completion point improves from **58 to 53 testbench cycles** for the same unaligned 60-byte frame, or from the original serialized 117 cycles to 53 cycles (about **2.21x** for the cumulative directed queue-level slice). A repeated notify without a new descriptor is explicitly tested not to re-emit the frame or corrupt the used ring. The strengthened wide test also publishes two independent descriptor chains behind one doorbell and verifies two exact 60-byte frames, used IDs 0/2, and final used index 2; that test exposed and now prevents a real batch-drain bug in which TX packet cursors were not reset when completion immediately re-checked the avail ring. This is still not wire-rate evidence: multiple available TX descriptors are not yet batch-prefetched as a group, RX/TX completion writes remain serialized, and frame buffering remains behavioral rather than SRAM-backed. Timing impact: two small response-capture flags are added per queue engine; the speculative read uses the same registered request path and creates no new memory-arbitration combinational loop.

- **Full-system pipelined-loopback evidence, netboot7:** the remote `hyp8-net-netboot7-pgo-build` completed with scalar/SMT2 lint `%Error=0`, linked the optimized wide-mode model successfully, and ran `hyp8_net_virtio_loopback_asm.elf` to `SUCCESS` in **4614 cycles**. The prior corresponding netboot4 loopback measurement was **6076 cycles**, so the committed DMA-read/TX payload pipelining slice is about **1.32x faster** for this full-system directed loopback. This is stronger evidence than a queue leaf because the path includes the real hyp8 crossbar, dedicated network DMA master, virtio-mmio register access, descriptor/ring DMA, TX64/RX64 MAC loopback, and cache-invalidation sideband. It is still not wire-rate evidence: the test uses a small directed frame and does not yet include burst-coalesced reads, descriptor/avail pipelining, write bursting, SRAM-backed buffering, or external PHY traffic.

- **Interrupt-safe used-ring write completion, 2026-12-02:** the leaf memory protocol now carries explicit serialized write-completion responses through `g6lc_net_dma64` and both memory arbiters instead of treating writes as complete at acceptance. TXQ and RXQ wait for the final used-index write completion before raising the virtio used-event interrupt. This closes a real ordering gap: payload writes, used element writes, the used-index update, interrupt visibility and the device-write cache-invalidation sideband are now ordered by the DMA path rather than by timing coincidence. Directed leaf evidence routes a multi-port write completion back to the owning port; the wide two-packet TX test still passes and its first completion moves only from 53 to 54 testbench cycles in the small synchronous memory model. This correctness gate is also the prerequisite for future write pipelining/bursting: acceptance may later be decoupled from completion, but final interrupt-visible publications must still drain in order. Timing impact: one write-owner bit/pending bit per arbiter and one wait state per queue publication are added; no valid-ready loop or additional memory-width mux is introduced.

- **Pipelined TX payload reads, 2026-12-02:** `g6lc_net_txq` now issues independent payload chunks back to back instead of waiting for every exact-length read response. Request lengths are carried in an eight-entry in-order FIFO and returned bytes are written contiguously into the store-and-forward packet memory. The strengthened unaligned `tb_g6lc_net_txq64` memory model returns reads four cycles later; it observes `max_inflight=5` instead of `1`, and the directed 60-byte-frame completion point improves from **117 to 68 testbench cycles** (about 1.72x for this small directed slice). Correctness still includes byte-exact wide emitted payload, used-ring publication, and no TX fault. This is measured queue-level evidence, not wire-rate evidence: descriptor-chain walking remains one packet at a time, completion writes remain serialized, AXI requests are still single-beat rather than bursted, and the packet memory remains behavioral rather than SRAM-backed.
