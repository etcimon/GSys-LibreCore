#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Proxy py regression: transfer committed Storamic words across independent builds."""
import hashlib
import json
import os
from pathlib import Path
import subprocess


def main():
    manifest, = Path(os.environ["TH_DATA_DIR"]).glob("*/manifest.json")
    src = manifest.parent
    for name, expected in json.loads(manifest.read_text())["files"].items():
        if hashlib.sha256((src / name).read_bytes()).hexdigest() != expected:
            raise ValueError(f"source mismatch: {name}")
    out = Path(os.environ["TH_OUT_DIR"])
    top = "tb_g6lc_storamic_checkpoint_model"
    hyp = src / "verif/regress/remote/hyp8"
    flist = (hyp / "Flist.hyp8_mc_sim").read_text().splitlines()
    modules = ("cfg_pkg pkg checkpoint_pkg region_pkg axi_decode axi_memory checkpoint_ctrl "
               "checkpoint_io checkpoint_media store_guard sim_mem durable_store checkpoint_model")
    files = ["g6lc_storamic_" + mod for mod in modules.split()] + ["tc_sram", "tc_sram_wrapper", "sram"]
    inputs = []
    for name in files:
        line, = [s for s in flist if s.strip().endswith("/" + name + ".sv")]
        inputs.append(line.strip().replace("${CVA6_REPO_DIR}", str(src)))
    inputs.append(str(src / "verif/tb/storamic" / (top + ".sv")))
    images = []
    for delay, key in [(0, "MEDIA_WRITER"), (4, "MEDIA_READER")]:
        prefix = Path(os.environ[key])
        compiler = prefix / "bin/verilator_bin"
        directory = out / key
        command = [compiler, "--binary", "--timing", "-j", "2", "-Wno-fatal",
                   "-DG6LC_STORAMIC_MEDIA", f"+incdir+{hyp}", f"-GRspCycles={delay}",
                   "--top-module", top, *inputs, "--Mdir", directory, "-o", "check"]
        with (out / (key + ".log")).open("xb") as log:
            subprocess.run(command, env=dict(os.environ, VERILATOR_ROOT=str(prefix / "runtime")),
                           stdout=log, stderr=subprocess.STDOUT, check=True, timeout=300)
        image = directory / "check"
        images.append(image)
        print(key, json.dumps({str(p): hashlib.sha256(p.read_bytes()).hexdigest()
                              for p in (compiler, image)}))

    def run(image, args, expected, positive=True):
        result = subprocess.run([image, *args], cwd=out, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=30)
        print(result.stdout)
        if (result.returncode == 0) != positive or expected not in result.stdout:
            raise RuntimeError(f"unexpected media result: {args}")

    run(images[0], ["+media_export"], "STORAMIC_MEDIA_EXPORT v1 image=64 flash=1024 generation=1")
    media = out / "media.hex"
    (out / "media.part").rename(media)
    args = ["+media_import", "+media_flash_bytes=1024", "+media_image_bytes=64"]
    run(images[1], args, "STORAMIC_MEDIA_RECOVERED generation=1 rsp=4")
    run(images[1], args[:2] + ["+media_image_bytes=128"], "STORAMIC_MEDIA_GEOMETRY", False)
    words = media.read_text().splitlines()
    # Generation one uses bank 1, after 512 user bytes and the first 64-byte image.
    if len(words) != 128 or int(words[72], 16) != 0xa000:
        raise RuntimeError("unexpected v1 layout")
    words[72] = "000000000000a001"
    media.rename(out / "good.hex")
    media.write_text("\n".join(words) + "\n")
    run(images[1], args, "CHECKPOINT_MODEL_TIMEOUT", False)


if __name__ == "__main__":
    main()
