#!/usr/bin/env python3
"""Pull the remote PGO-built repo Verilator into the local APU cache home.

Mirrors what `apu_build_verilator` installs: bin/ + include/ + pgo.json +
source.id.  The remote content-addressed home is
  {REMOTE_ROOT}/toolchains/apu-repo-verilator/{identity}/pgo-{recipe}/
which the leaf already populated; copying it avoids a full local
compiler-PGO rebuild while staying bit-identical to the qualified tool.
"""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import testharness_proxy as th  # noqa: E402

REMOTE_DIR = (
    "/opt/testharness/toolchains/apu-repo-verilator/"
    "f94a3eef3691027d9e463cdb96f8e87e35554b10ac8539ccb3b51996fb63edaa/"
    "pgo-b08012852af6217b7319f2e8ea437709aad9b056ba0ff832e7a8faa4dd662ee0/"
)
# ~/.cache is root-owned on this WSL image; use a writable home sibling and
# point APU_VERILATOR_HOME at it for local builds.
LOCAL_HOME = Path.home() / "apu-verilator-pgo-v1"


def main() -> int:
    rem = th.Remote(th.HOST)
    rem.start_master()
    try:
        LOCAL_HOME.mkdir(parents=True, exist_ok=True)
        rem.pull(REMOTE_DIR, LOCAL_HOME,
                 excludes=["pgo-build-*", "build.lock", "source.after",
                           "*.o", "*.a", "*.gcda", "*.gcno"])
    finally:
        rem.close()
    print(f"PULLED -> {LOCAL_HOME}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
