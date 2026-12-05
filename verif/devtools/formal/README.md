# formal — formal-bench driving

Small collection: remote preparation and execution of the SystemVerilog
formal (sby/SMT2) benches. The canonical formal configuration lives in
`core/fetch_B/formal/` and `build-platform/scripts/install-formal.sh`;
this category holds remote operations wrappers.

- `prepare_remote_smt2pkg.py` / `test_remote_smt2pkg.py` — package the
  smt2/solver payload for harness execution and verify it.

The formal suite is a pending qualification gate for the virtio-net
SPEED_DUPLEX work — see `verif/net/README.md` before claiming completion.
