# harness — remote-testharness operations

Tooling for driving the remote RTL simulation host (`ovh_calltorch`,
accessed via `verif/regress/remote/testharness_proxy.py`). The harness runs
Verilator model binaries that write `run-hyp8.log` files mixing `[uart]`
per-char records, `[cycprog]` progress records (with `last_pc`), and
`[ptw-err]` page-table-walk fault records.

## Most useful files

- `remote_capture.py` — the workhorse single-command harness driver:
  `python remote_capture.py "<remote shell command>" [timeout]`. Handles
  ssh-master setup and key unlock. Copy next to any analysis script.
- `awscan_v4.py` — autonomous witness-verdict scanner: reconstructs UART
  text per run, extracts NETWIT/TOHTEST markers, detects kernel panics and
  init kills, and (careful) discriminates real tohost successes from
  `(tohost = 0)` budget-timeout artifacts. Designed to run in a loop on the
  harness itself (see `/tmp/autowatch.sh` pattern).
- `monitor_extract_generic.py` — extracts initramfs/archive bytes directly
  from a running simulator's `/proc/<pid>/maps` heap regions — the technique
  for recovering exactly what the model loaded.
- `wide-sql.remote.sh` — testdb SQL query pack: run inventory by
  kind/test/verdict, log sizes, cycle extents against the harness trace
  database. The reference for testdb schema usage.
- `postpass_capacity_watch.py`, `start_postpass_watcher.sh` — the
  capacity/watcher handoff pattern: how long-running autonomous monitors
  were structured (scan loop + state files + verdict log).
- `remote_base_profile.py` — full push-build-profile round trip: syncs
  sources to the harness, builds, profiles, returns results.
- `launch_mux_ab.sh`, `seed_storamic_watcher_bopt4.sh` — A/B launch
  patterns for model/firmware variant discrimination experiments.
- `build_launch_*.py`, `relaunch_*.py` — the standard build+launch idiom:
  construct firmware/model artifacts, start the sim with correct plusargs
  (`+tohost_addr`, `+max-cycles`, `+smt_cyc_progress`), record pids.
- `upload_chunks.sh` (ops category) — chunked base64 upload transport that
  survives Windows-ssh command-length/quoting limits; the reliable way to
  push files when `Remote.push` is unavailable.
- `launch_ckpt_shards.py`, `ckpt_verify_orchestrator.py` — detached multi-shard
  Storamic checkpoint suite launcher (`setsid -f` + liveness retry) and build-
  completion orchestrator.
- `remote_procs_status.py` — lightweight harness process & `/proc/loadavg`
  inspector for active builds/simulations.
- `smoke_generic.py` — standalone hyp8 smoke + log-cleanliness census runner for
  any built `<run_tag>`.

## Key lessons encoded here

- UART output must be reconstructed from `[uart]` per-char records;
  `uart.txt` is unreliable.
- `*** SUCCESS ***` followed by `(tohost = 0)` is a harness TIMEOUT
  artifact, never a pass. Genuine verdicts are nonzero-tohost exits or
  kmsg markers.
- `pkill` self-match traps killed sessions — kill sims by explicit pid.
- Windows ssh mangles long/env-bearing commands: use `th-proxy` Python API
  or chunked uploads, never long inline shell.

## Harness operational notes (ovh_calltorch)

- **DNS failure mode (fixed 2025-12-05):** if curl/git/npm fetches fail with total timeouts and `code=000`,
  check `systemctl is-active systemd-resolved`. The observed root cause was the loopback interface
  carrying a stray `10.0.2.15/8` while missing the standard `127.0.0.1/8`, so systemd-resolved could not
  bind its `127.0.0.53:53` stub listener and crash-looped. Fix: `sudo ip addr add 127.0.0.1/8 dev lo`
  then `sudo systemctl reset-failed systemd-resolved && sudo systemctl restart systemd-resolved`.
  The stray address was a runtime accident, not persistent netplan config; do not remove `10.0.2.15/8`
  blindly in case harness-side tooling depends on it.
- Passwordless sudo is available on the harness user.
- `mux_client_request_session: read from master failed` messages usually accompany otherwise successful
  commands; treat them as transport noise unless the command output is actually missing.
