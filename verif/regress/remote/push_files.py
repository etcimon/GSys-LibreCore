#!/usr/bin/env python3
"""Push individual files to the remote repo via testharness_proxy Remote.push."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import testharness_proxy as thp

REPO = Path(r"E:\cva6")
REMOTE_REPO = "/opt/testharness/repo"

FILES = [
    "corev_apu/apu/g6lc_apu_vnpump.sv",
    "verif/tb/apu/tb_g6lc_apu_vnpump.sv",
    "corev_apu/apu/tools/vn_golden.py",
    "corev_apu/apu/tools/vn_native_execution.py",
    "corev_apu/apu/tools/test_vn_semaphore_resource.py",
]


def main():
    rem = thp.Remote("ovh_calltorch")
    try:
        for rel in FILES:
            local = REPO / rel
            remote_path = f"{REMOTE_REPO}/{rel}"
            rem.run(f"mkdir -p {thp.shlex.quote(str(Path(remote_path).parent))}")
            rem.push(local, remote_path)
        out = rem.run(
            "cd /opt/testharness/repo && sha256sum " + " ".join(FILES),
            capture=True,
        )
        sys.stdout.write(out.stdout)
    finally:
        rem.close()


if __name__ == "__main__":
    main()
