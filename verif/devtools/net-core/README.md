# net-core — virtio/MAC/DMA datapath automation

Automation for the virtio-net transport, MAC, DMA engines, queues, and
loopback benches — the leaf-level validation beneath the witness campaign.
The RTL lives in `corev_apu/net/`; testbenches in `verif/tb/net/`; the
canonical lint matrix is `verif/net/run_net_lint_matrix.sh` and
`verif/net/run_soc_net_lint.sh`.

## Most useful files

- `run_rxcsum_soc_mode0_lint.py` / `run_rxcsum_soc_mode4_lint.py` /
  `run_txcsum_soc_mode4_lint.py` — checksum-offload lint/validation
  runners in both SoC integration modes.
- `lint_link_status_remote.py` — the link-status exposure lint run.
- `run_net_loopback_asm.py` / `run_net_loopback_smoke.py` /
  `run_net_mmio_smoke.py` — fast smoke patterns for the mmio/loopback
  leaves; the quick pre-Linux confidence check.
- `launch_net_linux_boot.py` — minimal Linux-on-net-boot launcher.
- `push_stq_leaf.py` / `push_run_stq_leaf.py` — leaf push+run idiom.
