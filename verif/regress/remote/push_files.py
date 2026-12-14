#!/usr/bin/env python3
"""Push individual files to the remote repo via testharness_proxy Remote.push."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import testharness_proxy as thp

REPO = Path(r"E:\cva6")
REMOTE_REPO = "/opt/testharness/repo"

FILES = [
    "corev_apu/hdmi/g6lc_hdmi_linebuf.sv",
    "corev_apu/hdmi/g6lc_hdmi_scanout.sv",
    "verif/tb/hdmi/tb_g6lc_hdmi_display_top.sv",
    "verif/tb/hdmi/run-hdmi-display-top.sh",
    "verif/tb/apu/tb_g6lc_apu_alu64.sv",
    "verif/tb/apu/run-apu-alu64.sh",
    "verif/tb/apu/run-apu-ci.sh",
]


def main():
    rem = thp.Remote("ovh_calltorch")
    try:
        for rel in FILES:
            local = REPO / rel
            remote_path = f"{REMOTE_REPO}/{rel}"
            # Remote.push truncates in place; remove first so a changed file
            # cannot corrupt a hardlinked basis copy.
            rem.run(f"rm -f {thp.shlex.quote(remote_path)}")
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
