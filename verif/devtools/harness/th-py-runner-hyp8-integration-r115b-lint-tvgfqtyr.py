#!/usr/bin/env python3
import concurrent.futures
import json
import os
import subprocess
import sys
import time
from pathlib import Path

run_dir = Path(__file__).resolve().parent
scripts_dir = run_dir / "scripts"
data_dir = run_dir / "data"
out_dir = run_dir / "output"
out_dir.mkdir(parents=True, exist_ok=True)

threads = int(os.environ.get("TH_PROXY_THREADS", "1"))
tag = os.environ.get("TH_PROXY_TAG", "py-runner")


def run_one(script: Path) -> dict:
    log_path = out_dir / f"{script.stem}.log"
    t0 = time.time()
    script_out = out_dir if len(script_files) == 1 else out_dir / script.stem
    script_out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env["TH_SCRIPT"] = str(script)
    env["TH_SCRIPT_NAME"] = script.stem
    env["TH_DATA_DIR"] = str(data_dir)
    env["TH_OUT_DIR"] = str(script_out)
    env["TH_RUN_DIR"] = str(run_dir)
    env["TH_PROXY_TAG"] = tag
    proc = subprocess.run(
        [sys.executable, "-u", str(script)],
        cwd=run_dir if len(script_files) == 1 else script_out,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    log_path.write_text(proc.stdout)
    return {"script": script.name, "rc": proc.returncode,
            "time": time.time() - t0, "output": str(script_out)}


script_files = sorted(
    p for p in scripts_dir.iterdir()
    if p.suffix == ".py" and p.name != "__th_py_runner__.py"
)
summary = {
    "tag": tag,
    "threads": threads,
    "start": time.strftime("%Y-%m-%dT%H:%M:%S"),
    "scripts": [s.name for s in script_files],
}
t0_all = time.time()
workers = min(max(1, threads), max(1, len(script_files)), len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else (os.cpu_count() or 1))
summary["workers"] = workers
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    results = list(ex.map(run_one, script_files))
summary["results"] = results
summary["wall"] = time.time() - t0_all
summary["max_rc"] = max((r["rc"] for r in results), default=0)
(out_dir / "summary.json").write_text(json.dumps(summary, indent=2))
summary_lines = [
    f"tag={tag} threads={threads} scripts={len(script_files)} "
    f"wall={summary['wall']:.1f}s max_rc={summary['max_rc']}",
]
summary_lines += [f"{r['rc']:3d} {r['time']:.1f}s {r['script']}" for r in results]
(out_dir / "summary.txt").write_text("\n".join(summary_lines) + "\n")
sys.exit(summary["max_rc"])
