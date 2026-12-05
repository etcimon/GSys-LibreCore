# net-phy — physical-layer bench automation

PCS/PMA/XGMII/GMII physical-layer validation: 64b/66b gearbox, scrambler,
block-lock, BER monitor, serializer benches, and their canonical-loopback
analysis series.

## Most useful files

- `analyze_canonical_pcs.py` and variants — the canonical PCS analysis
  family: pc-histogram classification of simulation state for the PCS
  loopback benches. `classify_iqkill_pcs.py` is the compact reference.
- `build_launch_initblsstc12.py` / `build_launch_blshj12.py` — full
  build+launch automation for the block-sync test series: the most complete
  PHY-bench assembly examples.
- `run_pma16_soc_mode4_lint.py`, `launch_gmii_soc_lints.py` — lint-matrix
  drivers for the PMA16/GMII leaves in SoC integration modes.
- `include_initblsstc12_automation.py` — include-file generation for the
  bench series.
