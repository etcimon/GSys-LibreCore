#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Compare fresh native builds from one retained VGSYS auto-PGO emission."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

from apu_replay_pair import checked, fingerprint
from apu_sim_pgo import receipt_valid, sha


def compile_scope(text, phase, selected, expected=None):
    commands = [(m[1], line) for line in text.splitlines()
                if (m := re.search(r" -c -o (\w+\.o) ", line))]
    objects = {name for name, _ in commands}
    profiled = {name for name, line in commands if f"-fprofile-{phase}=" in line}
    if (not objects or len(objects) != len(commands) or profiled != (set(selected) or objects)
            or (expected is not None and objects != expected)):
        raise ValueError(f"unexpected {phase} compilation scope")
    return objects


def build(source, dest, compiler, selected, sessions, tb, jobs):
    dest.mkdir()
    model = dest / "model"
    model.mkdir()
    profile = dest / "profile"
    profile.mkdir()
    for path in source.iterdir():
        if path.suffix in (".cpp", ".h", ".mk"):
            shutil.copyfile(path, model / path.name)
    overlay = "hyp8-packed-tiled"
    shutil.copytree(source / overlay, model / overlay)
    if list(model.rglob("*.o")):
        raise ValueError("not a clean native build")
    make = ["make", "-j", str(jobs), "-f", "Vtb_g6lc_apu_vgsys.mk", "-f",
            overlay + "/rules.mk", "-f", "scope.mk", "OBJCACHE=", "CXX=" + compiler,
            "LINK=" + compiler, "OPT_FAST=-O3", "OPT_SLOW=-O1", "OPT_GLOBAL=-O2"]
    image = model / "tb_g6lc_apu_vgsys"
    env = dict(os.environ, CCACHE_DISABLE="1")
    for key in ("MAKEFLAGS", "GCOV_PREFIX", "GCOV_PREFIX_STRIP", "GCOV_ERROR_FILE"):
        env.pop(key, None)
    elapsed, work = {}, []
    def execute(name, command, cwd):
        log = dest / (name + ".log")
        with log.open("x") as stream:
            start = time.monotonic_ns()
            subprocess.run(command, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT,
                           check=True, timeout=1800)
            elapsed[name] = time.monotonic_ns() - start
        return log

    expected = None
    for phase in ("generate", "use"):
        flags = (f"-fprofile-generate={profile} -fprofile-update=atomic" if phase == "generate"
                 else f"-fprofile-use={profile} -fprofile-correction -Werror=coverage-mismatch "
                      "-Wno-error=missing-profile -flto=auto")
        # A private target-specific variable prevents propagation to prerequisites.
        scope = " ".join(selected) + ": private " if selected else ""
        (model / "scope.mk").write_text(f"{scope}CXXFLAGS += {flags}\n"
                                       f"tb_g6lc_apu_vgsys: private LDFLAGS += {flags}\n")
        command = list(make)
        if phase == "use":
            if selected:
                for obj in selected:
                    command.extend(["-W", obj[:-2] + ".cpp"])
            else:
                command.append("-B")
        log = execute(phase, command, model)
        text = log.read_text()
        observed = compile_scope(text, phase, selected, expected)
        if phase == "generate":
            expected = set(selected) or observed
            for i, argv in enumerate(sessions):
                log = execute(f"train-{i}", [image, *argv], tb)
                work.append(checked(log, argv[0].split("=", 1)[1], False))
            profiles = [p for p in profile.rglob("*.gcda") if p.stat().st_size]
            if not profiles or any(not any(p.name.endswith(obj[:-2] + ".gcda") for p in profiles)
                                   for obj in selected):
                raise ValueError("missing profile data")
    result = dict(elapsed_ns=elapsed, work=work, profiles=len(profiles), sha256=sha(image),
                  selected=selected, jobs=jobs, profile_use_objects=len(observed))
    (dest / "cost.json").write_text(json.dumps(result, indent=2))
    print(dest.name, elapsed, len(profiles), len(observed), flush=True)
    return result


def compare(receipt, plan, tb, out, jobs):
    report = json.loads(receipt.read_bytes())
    if (not receipt_valid(report, report["requestSha256"]) or report["top"] != "tb_g6lc_apu_vgsys"
            or jobs <= 0 or not report["request"]["optLto"]):
        raise ValueError("expected a valid LTO VGSYS receipt and positive job count")
    source = Path(report["binary"]).parent
    request = report["request"]
    if sha(request["cxx"]) != request["cxxSha256"]:
        raise ValueError("changed compiler")
    selected = plan["objects"]
    if (not selected or len(set(selected)) != len(selected)
            or sha(source / "Vtb_g6lc_apu_vgsys_classes.mk") != plan["classes_sha256"]):
        raise ValueError("empty or duplicate selection")
    for obj in selected:
        if not re.fullmatch(r"\w+\.o", obj):
            raise ValueError("invalid object")
        unit = obj[:-2] + ".cpp"
        if (sha(source / unit) != plan["sources"][unit]
                or (source / "hyp8-packed-tiled" / unit).exists()):
            raise ValueError("stale or overlaid selection")
    sessions = json.loads(request["training"]["cases"])
    inputs = [p for p in source.rglob("*") if p.suffix in (".cpp", ".h", ".mk")]
    training = dict(request["trainingInputs"])
    for args in sessions:
        if not re.fullmatch(r"\+vec=\w+", args[0]):
            raise ValueError("expected VGSYS training tape")
        for ext in (".hex", ".exp", ".json"):
            path = tb / "vn_vectors" / (args[0].split("=", 1)[1] + ext)
            if sha(path) != training["@source@/verif/tb/apu/vn_vectors/" + path.name]:
                raise ValueError("training tape differs from receipt")
            inputs.append(path)
    before = fingerprint(inputs)
    out.mkdir()
    results = [build(source, out / scope, request["cxx"], objects, sessions, tb, jobs)
               for scope, objects in (("selective", selected), ("broad", []))]
    if results[0]["work"] != results[1]["work"] or before != fingerprint(inputs):
        raise ValueError("training or input drift")
    (out / "comparison.json").write_text(json.dumps(dict(inputs=before, results=results,
        receipt_sha256=sha(receipt), scope="native build plus training; no verilation"), indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("receipt", "plan", "tb", "out"):
        parser.add_argument("--" + key, type=Path, required=True)
    parser.add_argument("--jobs", type=int, required=True)
    options = parser.parse_args()
    compare(options.receipt, json.loads(options.plan.read_bytes()), options.tb.resolve(),
            options.out.resolve(), options.jobs)
