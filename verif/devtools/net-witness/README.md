# net-witness — virtio-net witness campaign automation

Automation for the virtio-net qualification campaign: OpenWrt userspace
witnesses (`NETWIT_*` markers) and static probes (`NETPROBE_*` markers)
booted on the hyp8 RTL sim. The authoritative campaign documentation is
`verif/net/README.md` and `verif/openwrt/README.md`; the builders
themselves live in `verif/net/` and `verif/openwrt/`. This category holds
the operational wrappers that launched, watched, and analyzed individual
runs.

## Most useful files

- `prepare_launch_witness_hitmax*.py` — the witness preparation/launch
  family: model selection, firmware wiring, plusarg construction. The
  hitmax series validated L2/memory-system variants; the structure is the
  template for any new witness launch.
- `build_launch_sstc_witnesses.py` — multi-witness fleet launch pattern
  (several correlated sims in parallel with consistent tagging).
- Entropy-fix era tooling (grep `rng-seed`, `entropy`): the witness-side
  resolution of the guest-kernel entropy livelock — see
  `verif/net/README.md` for the full analysis.
- tohost A/B drivers — now promoted to `verif/net/drv_tohtest_*.sh` and
  `verif/net/netprobe_tohost_test_init.sh` (canonical location).

## Campaign state markers

- First end-to-end SPEED_DUPLEX evidence: `NETWIT_LINK_STATUS carrier=1
  state=up speed=1000` (witness w43).
- Open question preserved in `verif/net/README.md`: the post-traffic init
  SIGSEGV attribution (environment vs pre-existing RX-path defect), under
  discrimination by the w47ctl/w48rep A/B pair.
