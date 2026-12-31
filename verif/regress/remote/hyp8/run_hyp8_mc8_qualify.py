#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Isolated MC8 4-core/8-hart Storamic + OpenWrt/Bun qualification campaign.

Promoted from the part7t remote campaign harness. Emits individual check gates
to checks.json and never infers a subsystem pass from boot or SKIP verdicts:
  1. build verification (driver.rc, model SHA-256, 4 lints, MC8 param map)
  2. directed 8-hart coherence + L1/L2/L3 hardware prefetch traffic counters
  3. mc_pmu_l3 RVFI trace-delta vs [mc_cache] counter agreement
  4. Storamic checkpoint boot test
  5. OpenWrt 8-hart SMP boot with RV64 Bun netvalidate.ts + periphcheck.ts
     (saves a live snapshot at G6LC_OPENWRT_READY)
  6. Snapshot restore + post-resumption Bun resumecheck.ts validation

Every stage ingests into its own isolated tracedb SQLite file and asserts that
the ingested model_sha matches the built Variane_testharness digest.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import subprocess
import sys
import time


MC_DIRECTED = (
    "mc_all_harts_present",
    "mc_l2_write_read",
    "mc_l3_stride_scan",
    "mc_l3_evict_inclusion",
)
REQUIRED_CFG = {
    "NrCores": 4,
    "NrHarts": 2,
    "HwPrefetchEn": 1,
    "L2En": 1,
    "L3En": 1,
    "L2PrefetchEn": 1,
    "L3PrefetchEn": 1,
    "StoramicCheckpointEn": 1,
    "StoramicIoEn": 1,
}


def digest(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


class Campaign:
    def __init__(self, args: argparse.Namespace) -> None:
        self.args = args
        self.work = Path(args.work_dir).resolve()
        self.runs = Path(args.runs_root).resolve() if args.runs_root else self.work.parent
        self.build = self.runs / args.build_tag
        self.driver = self.runs / args.resume_tag if args.resume_tag else self.build
        self.asset = self.runs / args.asset_tag if args.asset_tag else None
        self.scripts = Path(args.scripts_dir).resolve() if args.scripts_dir else self.work
        self.checks: dict[str, dict] = {}

    def record(self, name: str, passed: bool, **details) -> None:
        self.checks[name] = dict(passed=bool(passed), **details)
        (self.work / "checks.json").write_text(
            json.dumps(self.checks, indent=2), encoding="utf-8"
        )
        print(name, self.checks[name], flush=True)

    def wait_for_model(self) -> Path:
        deadline = time.time() + self.args.wait_hours * 3600
        while time.time() < deadline and not (self.driver / "driver.rc").exists():
            time.sleep(45)
        if not (self.driver / "driver.rc").exists():
            self.record("build", False, status="waiting_timeout")
            raise SystemExit("no final integration verdict")
        data = json.loads((self.driver / "output/results.json").read_bytes())
        if data["status"] != "build_complete":
            self.record("build", False, status=data["status"])
            raise SystemExit("no qualified model")
        model = self.build / "output/model/Variane_testharness"
        # Older build drivers ignored simulator aborts during training.
        for log in sorted((model.parent / "pgo-train").glob("train[0-9]*.log")):
            with log.open(errors="replace") as lines:
                fault = next((line for line in lines if re.search(r"%(Error|Fatal):|Assertion failed in ", line)), None)
            if fault:
                self.record("build", False, status="training_error", log=str(log), error=fault.strip())
                raise SystemExit("training simulation failed; not launching qualification")
        env_args = json.loads((self.build / "output/command-build.json").read_bytes())["env"]
        cfg_path = self.build / "cfg/mc-param-map.json"
        cfg = json.loads(cfg_path.read_bytes())
        capture = json.loads((self.build / "cfg/cfg-capture.json").read_bytes())
        ok = (
            (self.driver / "driver.rc").read_text(encoding="utf-8").strip() == "0"
            and (not self.args.resume_tag or data.get("resumedFrom") == self.build.name)
            and data["status"] == "build_complete"
            and data["build"]["rc"] == 0
            and data["build"].get("compilerDepChecked") is True
            and data["build"].get("runtimeDepChecked") is True
            and data["build"]["compilerDepSha256"] == data["verilatorBinSha256"]
            and capture.get("compilerSha256") == data["verilatorBinSha256"]
            and capture["runtimeHeaderSha256"] == data["runtimeVerilatedFuncsSha256"]
            and capture["profiles"]["mc"]["paramMapSha256"] == digest(cfg_path)
            and digest(model) == data["build"]["modelSha256"]
            and env_args["SOFT_LADDER_BUILD_TARGET"] == "g6lc64_hyp8_mc"
            and env_args["HYP8_STORAMIC_CKPT_WORDS"] == "33554432"
            and env_args["HYP8_STORAMIC_CKPT_NO_BOOT_CLEAR"] == "1"
            and all(cfg.get("G6LCCfg." + k) == v for k, v in REQUIRED_CFG.items())
            and all(
                data["lint"][p]["rc"] == 0
                for p in ("scalar", "smt2", "storamic-scalar", "mc")
            )
        )
        self.record("build", ok, status=data["status"], model=data["build"].get("modelSha256"))
        if not ok:
            raise SystemExit("build failed or wrong model; not launching simulations")
        return model

    def invoke(self, name: str, script: str, *script_args: str, **options: str) -> tuple[int, Path]:
        run = self.work / name
        run.mkdir()
        out = run / "output"
        out.mkdir()
        env = dict(
            os.environ,
            TH_OUT_DIR=str(out),
            TH_DATA_DIR=str(self.work / "custom"),
            HYP8_INT_TAG=self.build.name,
            G6LC_SIM_THREADS=str(self.args.sim_threads),
            **options,
        )
        with (run / "driver.log").open("x", encoding="utf-8") as log:
            rc = subprocess.call(
                [sys.executable, "-u", str(self.scripts / script), *script_args],
                env=env,
                cwd=run,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
        (run / "driver.rc").write_text(str(rc), encoding="utf-8")
        return rc, out

    def ingest(self, name: str, expected: list[str] | tuple[str, ...]) -> None:
        db_path = self.work / f"{name}.sqlite"
        rc = subprocess.call(
            [
                sys.executable,
                str(self.scripts / "ingest.py"),
                "--db",
                str(db_path),
                "--runs-root",
                str(self.work),
                name,
            ]
        )
        with sqlite3.connect(f"file:{db_path}?mode=ro", uri=True) as db:
            rows = db.execute(
                "SELECT test, model_sha, log_bytes FROM run WHERE tag=?", (name,)
            ).fetchall()
        ok = (
            rc == 0
            and set(expected) == {r[0] for r in rows}
            and all(sha == self.checks["build"]["model"] and size > 0 for _, sha, size in rows)
        )
        self.record(name + "-ingest", ok, rc=rc, rows=rows)

    def directed(self) -> None:
        rc, out = self.invoke(
            "directed",
            "run_hyp8_mc_directed.py",
            HYP8_MC_TESTS=" ".join(MC_DIRECTED),
            HYP8_TEST_DEFINES="NHARTS=8",
            HYP8_MAX_CYCLES="12000000",
            HYP8_PLUSARGS=(
                "+smt_stats +smt_cyc_progress=500000 +rvfi_notrace "
                "+core_notrace +quiet_axi +storamic_ckpt_report"
            ),
        )
        tests = json.loads((out / "mc-directed-results.json").read_bytes())["tests"]
        totals = dict(l1_requests=0, l1_responses=0, l2_pf_issue=0, l3_pf_issue=0)
        for name in MC_DIRECTED:
            case = tests.get(name, {})
            log = out / (name + ".log")
            text = log.read_text(errors="replace") if log.exists() else ""
            success = (
                case.get("state") == "pass"
                and "*** SUCCESS ***" in text
                and not re.search(
                    r"DRAM-OVERFLOW|%Error|Response Errored|\*\*\* FAILED|\[mc_verdict\] (?:HELD|FAIL)",
                    text,
                )
            )
            self.record(name, success, state=case.get("state"), cycles=case.get("cycles"))
            if not success:
                continue
            for line in text.splitlines():
                if "[hwpf] final " in line:
                    totals["l1_requests"] += int(re.search(r"\breq=(\d+)", line)[1])
                    totals["l1_responses"] += int(re.search(r"\brsp=(\d+)", line)[1])
                if "[mc_cache]" in line:
                    for key in ("l2_pf_issue", "l3_pf_issue"):
                        totals[key] += int(re.search(rf"\b{key}=(\d+)", line)[1])
        self.record("prefetch-traffic", rc == 0 and min(totals.values()) > 0, **totals)
        self.ingest("directed", MC_DIRECTED)

    def pmu(self) -> None:
        rc, out = self.invoke(
            "pmu",
            "run_hyp8_mc_directed.py",
            HYP8_MC_TESTS="mc_pmu_l3",
            HYP8_TEST_DEFINES="NHARTS=8",
            HYP8_MAX_CYCLES="12000000",
            HYP8_PLUSARGS=(
                "+smt_stats +rvfi_cycle_stamp +core_notrace +quiet_axi +storamic_ckpt_report"
            ),
        )
        info = json.loads((out / "mc-directed-results.json").read_bytes())["tests"]["mc_pmu_l3"]
        self.ingest("pmu", ["mc_pmu_l3"])
        text = (out / "mc_pmu_l3.log").read_text(errors="replace")
        cache = next(line for line in text.splitlines() if "[mc_cache]" in line)
        counters = {k: int(v) for k, v in re.findall(r"\b(\w+)=(\d+)", cache)}
        base = int(info["tohost"], 16)
        slots = {base + off: key for off, key in zip((16, 24, 32), ("l3_miss", "l3_hit", "l2_miss"))}
        deltas: dict[str, int] = {}
        pat = re.compile(r"\bmem 0x([0-9a-fA-F]+) 0x([0-9a-fA-F]+)")
        with (out / "trace_rvfi_hart_00.dasm").open(errors="replace") as stream:
            for line in stream:
                if (m := pat.search(line)) and (addr := int(m[1], 16)) in slots:
                    deltas[slots[addr]] = int(m[2], 16)
        passed = (
            rc == 0
            and info["state"] == "pass"
            and "*** SUCCESS ***" in text
            and len(deltas) == 3
            and all(v > 0 and 0 <= counters[k] - v <= 64 for k, v in deltas.items())
        )
        self.record("pmu", passed, delta=deltas, counters=counters)

    def storamic(self) -> None:
        rc, out = self.invoke(
            "storamic",
            "run_hyp8_storamic_ckpt.py",
            HYP8_CKPT_TESTS="boot",
            HYP8_CKPT_SRC=str(self.work / "custom"),
            HYP8_MAX_CYCLES="2000000",
            HYP8_PLUSARGS="+rvfi_notrace +core_notrace",
        )
        info = json.loads((out / "storamic-ckpt-results.json").read_bytes())
        self.record("storamic-boot", rc == 0 and info["cases"]["boot"]["pass"], rc=rc)
        self.ingest("storamic", ["boot"])

    def boot(self, model: Path) -> bool:
        assert self.asset is not None
        asset = json.loads((self.asset / "output/asset.json").read_bytes())
        if digest(Path(asset["firmware"])) != asset["firmwareSha256"]:
            raise ValueError("firmware changed")
        job = dict(
            action="save",
            model=str(model),
            firmware=asset["firmware"],
            cap=self.args.openwrt_cap,
            trigger=dict(marker="G6LC_OPENWRT_READY"),
            extra_flags=[
                "+smt_cyc_progress=500000",
                "+stall_census",
                "+hang_dump=8000",
                "+quiet_axi",
                "+storamic_ckpt_report",
            ],
        )
        rc, out = self.invoke("openwrt", "hyp8_snapshot.py", "--worker", json.dumps(job))
        self.ingest("openwrt", ["snapshot"])
        uart = out.parent / "uart.txt"
        text = uart.read_text(errors="replace") if uart.exists() else ""
        boot_ok = (
            rc == 0
            and "G6LC_OPENWRT_READY" in text
            and (out.parent / "checkpoint.json").is_file()
            and not re.search("Kernel panic|Oops:|unhandled signal|Segmentation fault", text)
        )
        self.record("boot", boot_ok, rc=rc)
        for prefix in ("NETVAL", "PERIPH"):
            ok = bool(
                re.search(rf"\b{prefix}_BEGIN ", text)
                and re.search(rf"\b{prefix}_END pass=[1-9]\d* fail=0\b", text)
                and re.search(rf"\b{prefix}_RUN_RC=0\b", text)
                and not re.search(rf"\b{prefix}_\w+ FAIL\b", text)
            )
            self.record(
                prefix,
                ok,
                passed_cases=re.findall(rf"\b({prefix}_\w+) PASS\b", text),
                failed_cases=re.findall(rf"\b({prefix}_\w+) FAIL\b", text),
                skipped_cases=re.findall(rf"\b({prefix}_\w+) SKIP\b", text),
            )
        rx = re.findall(r"\bNETVAL_HL_RXSEEN_\w+ PASS rx_delta=(\d+)", text)
        self.record("NETVAL_HL_RXSEEN", bool(rx) and all(int(n) >= 32 for n in rx), deltas=rx)
        for key in ("NETVAL_HL_MTUSWEEP", "PERIPH_USB_ID", "PERIPH_PCI_ID"):
            self.record(key, re.search(rf"\b{key}_\w+ PASS\b", text) is not None)
        can_skips = re.findall(r"\b(PERIPH_CAN_\w+) SKIP\b", text)
        can_fails = re.findall(r"\b(PERIPH_CAN_\w+) FAIL\b", text)
        self.record(
            "PERIPH_CAN_ABSENT_SKIP",
            "PERIPH_CAN_DEVICES" in can_skips and not can_fails,
            expected_skip=can_skips,
            unexpected_fail=can_fails,
            note="CAN absent from Flist.hyp8_mc_sim; RTL leaf coverage is in run_hyp8_peripherals.py",
        )
        self.record(
            "eight-online",
            re.search(r"PERIPH_SYS_CPUS PASS online=0-7 possible=\S+ present=8\b", text) is not None,
        )
        return boot_ok

    def resume_bun(self) -> None:
        run = self.work / "resume"
        run.mkdir()
        out = run / "output"
        out.mkdir()
        job = dict(
            action="resume",
            resume="openwrt",
            input="/usr/bin/bun /etc/netvalidate/resumecheck.ts; echo RESVAL_RUN_RC=$?\n",
        )
        env = dict(
            os.environ,
            TH_OUT_DIR=str(out),
            TH_DATA_DIR=str(self.work / "custom"),
            HYP8_INT_TAG=self.build.name,
            G6LC_SIM_THREADS=str(self.args.sim_threads),
        )
        uart = run / "uart.txt"
        marker_seen = False
        with (run / "driver.log").open("x", encoding="utf-8") as log:
            proc = subprocess.Popen(
                [sys.executable, "-u", str(self.scripts / "hyp8_snapshot.py"), "--worker", json.dumps(job)],
                env=env,
                cwd=run,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            deadline = time.time() + self.args.resume_timeout
            while time.time() < deadline:
                if uart.is_file():
                    utext = uart.read_text(errors="replace")
                    if re.search(r"\bRESVAL_RUN_RC=\d+\b", utext):
                        marker_seen = True
                        time.sleep(2)
                        break
                if proc.poll() is not None:
                    break
                time.sleep(5)
            if proc.poll() is None:
                for sig in (signal.SIGTERM, signal.SIGKILL):
                    try:
                        os.killpg(proc.pid, sig)
                    except ProcessLookupError:
                        break
                    try:
                        proc.wait(timeout=15)
                        break
                    except subprocess.TimeoutExpired:
                        pass
            rc = proc.wait()
        (run / "driver.rc").write_text(str(rc), encoding="utf-8")
        self.ingest("resume", ["resume"])
        text = uart.read_text(errors="replace") if uart.exists() else ""
        rlog = (run / "run.log").read_text(errors="replace") if (run / "run.log").is_file() else ""
        restored = "[snapshot] restored cycle=" in rlog
        ok = bool(
            restored
            and marker_seen
            and re.search(r"\bRESVAL_BEGIN ", text)
            and re.search(r"\bRESVAL_END pass=[1-9]\d* fail=0\b", text)
            and re.search(r"\bRESVAL_RUN_RC=0\b", text)
            and not re.search(r"\bRESVAL_\w+ FAIL\b", text)
        )
        self.record(
            "resume-bun",
            ok,
            restored=restored,
            marker_seen=marker_seen,
            passed_cases=re.findall(r"\b(RESVAL_\w+) PASS\b", text),
            failed_cases=re.findall(r"\b(RESVAL_\w+) FAIL\b", text),
        )


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("build_tag", help="MC8 integration build tag under --runs-root")
    ap.add_argument("--resume-tag", help="integration driver tag that resumed build_tag in place")
    ap.add_argument("asset_tag", nargs="?", default=None, help="OpenWrt Bun firmware asset tag under --runs-root")
    ap.add_argument("--work-dir", default=".", help="isolated campaign working directory")
    ap.add_argument("--runs-root", default=None, help="parent directory holding build_tag and asset_tag (default: parent of work-dir)")
    ap.add_argument("--scripts-dir", default=None, help="directory containing remote runner scripts (default: work-dir)")
    ap.add_argument("--sim-threads", type=int, default=2)
    ap.add_argument("--wait-hours", type=float, default=14.0)
    ap.add_argument("--openwrt-cap", type=int, default=4000000000)
    ap.add_argument("--resume-timeout", type=int, default=1800)
    ap.add_argument("--skip-openwrt", action="store_true")
    ap.add_argument("--skip-resume", action="store_true")
    return ap.parse_args()


def main() -> int:
    args = parse_args()
    if not args.skip_openwrt and not args.asset_tag:
        raise SystemExit("asset_tag is required unless --skip-openwrt is passed")
    camp = Campaign(args)
    model = camp.wait_for_model()
    for stage in ("directed", "pmu", "storamic", "openwrt"):
        if stage == "openwrt" and args.skip_openwrt:
            continue
        try:
            if stage == "directed":
                camp.directed()
            elif stage == "pmu":
                camp.pmu()
            elif stage == "storamic":
                camp.storamic()
            else:
                saved = camp.boot(model)
                if saved and not args.skip_resume:
                    camp.resume_bun()
        except Exception as exc:
            camp.record(stage, False, error=str(exc))
    return int(not all(c["passed"] for c in camp.checks.values()))


if __name__ == "__main__":
    raise SystemExit(main())
