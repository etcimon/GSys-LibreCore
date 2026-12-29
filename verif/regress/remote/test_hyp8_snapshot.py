#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Receipt, Bun script framing, and Storamic skip-boot checks for hyp8_snapshot."""
import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

import hyp8_snapshot as snap
from hyp8_snapshot import (
    check_uart_assertions,
    firmware_succeeded,
    format_bun_script,
    pin,
    seal,
    seal_media_export,
    verify,
)

REPO_ROOT = Path(__file__).resolve().parents[3]


def _load_module(name: str, rel_path: str):
    path = REPO_ROOT / rel_path
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class SnapshotTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.run_dir = Path(temp.name)
        self.identity = dict(model_sha256="A", firmware_sha256="B", cap=100)
        self.partial = self.run_dir / "snapshot.part"
        self.partial.write_bytes(b"verilatorsave02\n" + (23).to_bytes(8, sys.byteorder)
                                 + b"model statevltsaved")
        (self.run_dir / "run.log").write_bytes(b"[snapshot] saved cycle=23\n")
        (self.run_dir / "uart.txt").write_bytes(b"boot\nroot@OpenWrt:/# ")

    def test_bounded_rvfi_not_silently_disabled(self):
        window = ["+rvfi_trace_lo=10", "+rvfi_trace_hi=30"]
        flags = snap.make_flags(0, window, 31)
        self.assertNotIn("+rvfi_notrace", flags)
        self.assertIn("+rvfi_cycle_stamp", flags)
        self.assertIn("+rvfi_notrace", snap.make_flags(0))
        for bad in (window[:1], window[1:], window + ["+rvfi_notrace"], window * 2,
                    ["+rvfi_trace_lo=31", "+rvfi_trace_hi=30"]):
            with self.assertRaises(ValueError):
                snap.make_flags(0, bad, 100)
        with self.assertRaises(ValueError):
            snap.make_flags(0, window, 30)

    def test_reusable_and_bound(self):
        seal(self.run_dir, self.identity, {"marker": "root@OpenWrt:/# "})
        for _ in range(2):
            self.assertEqual(verify(self.run_dir, self.identity), 23)
        for key in self.identity:
            with self.assertRaisesRegex(ValueError, "changed"):
                verify(self.run_dir, {**self.identity, key: "changed"})
        image = self.run_dir / "snapshot.bin"
        image.write_bytes(image.read_bytes().replace(b"model", b"other"))
        with self.assertRaisesRegex(ValueError, "digest"):
            verify(self.run_dir, self.identity)

    def test_relink_in_place(self):
        original = self.run_dir / "build"
        original.write_bytes(b"producer")
        archive = Path(pin(original, self.run_dir / "archive", executable=True))
        original.write_bytes(b"other binary")
        self.assertEqual(archive.read_bytes(), b"producer")
        archive.chmod(0o600)

    def test_incomplete_or_wrong_trigger(self):
        for trigger in ({"cycle": 24}, {"marker": "not reached"}):
            with self.assertRaises(ValueError):
                seal(self.run_dir, self.identity, trigger)
        self.partial.write_bytes(self.partial.read_bytes()[:-1])
        with self.assertRaisesRegex(ValueError, "trailer"):
            seal(self.run_dir, self.identity, {"cycle": 23})
        self.assertFalse((self.run_dir / "checkpoint.json").exists())

    def test_bun_script_framing_and_safety(self):
        resumecheck = Path(__file__).resolve().parents[2] / "net" / "resumecheck.ts"
        framed = format_bun_script(resumecheck.read_text(encoding="utf-8"), "/tmp/resumecheck.ts")
        self.assertTrue(framed.startswith("cat <<'__G6LC_BUN_SCRIPT_EOF__' > /tmp/resumecheck.ts\n"))
        self.assertTrue(framed.endswith("\n__G6LC_BUN_SCRIPT_EOF__\n/usr/bin/bun /tmp/resumecheck.ts\n"))
        colliding = format_bun_script("console.log('__G6LC_BUN_SCRIPT_EOF__');\n")
        self.assertIn("__G6LC_BUN_EOF_", colliding)
        for bad in ("relative.ts", "/tmp/../etc/passwd", "/tmp/bad;rm"):
            with self.assertRaises(ValueError):
                format_bun_script("console.log(1);\n", bad)

    def test_firmware_succeeded_mc_held125_and_negatives(self):
        self.assertTrue(firmware_succeeded("foo.elf *** SUCCESS *** (tohost = 0) after 500 cycles\n", 0))
        self.assertFalse(firmware_succeeded(
            "foo.elf *** SUCCESS *** (tohost = 0) after 500 cycles [cycle budget reached: no tohost verdict]\n", 120))
        held_log = (
            "foo.elf *** FAILED *** (tohost = 125) after 36425 cycles\n"
            "*** [mc_verdict] HELD: core(s) still clock-held at end of test, held_mask=1110 retired_mask=0001 (exit code 125)\n"
            "*** [mc_verdict] program exit code 0\n"
        )
        self.assertTrue(firmware_succeeded(held_log, 250))
        self.assertFalse(firmware_succeeded(held_log.replace("program exit code 0", "program exit code 2"), 250))
        self.assertFalse(firmware_succeeded(held_log + "*** [mc_verdict] FAIL: a core ran and then stopped retiring (exit code 126)\n", 250))

    def test_skip_boot_uart_assertions_and_media_seal(self):
        uart = self.run_dir / "uart.txt"
        uart.write_text("G6LC_SKIP_BOOT_RESUMED gen=1\nG6LC_RESUME_EXEC:PING\n", encoding="utf-8")
        check_uart_assertions(
            {"require_uart": "G6LC_SKIP_BOOT_RESUMED", "forbid_uart": "G6LC_BOOT_DONE"}, uart)
        uart.write_text("G6LC_BOOT_DONE\nG6LC_SKIP_BOOT_RESUMED gen=1\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "boot was not skipped"):
            check_uart_assertions(
                {"require_uart": "G6LC_SKIP_BOOT_RESUMED", "forbid_uart": "G6LC_BOOT_DONE"}, uart)

        media_part = self.run_dir / "media.part"
        media_part.write_bytes(b"0123456789abcdef\n" * 128)
        log = (
            "STORAMIC_CKPT_STATE final t=500 initialized=1 locked=0 busy=0 phase=0 "
            "valid=1 generation=1 policy_ready=1 policy_epoch=1 providers=1f present=1 "
            "paused=000 errors=000 map_gen=1 reset_gen=0 pauses=2 releases=2 issue=1 "
            "done=1 error=0 refuse=0 rec_active=0 rec_failed=0\n"
            "STORAMIC_MEDIA_EXPORT v1 image=64 flash=1024 generation=1\n"
        )
        seal_media_export(self.run_dir, log, {"model_sha256": "M", "firmware_sha256": "F", "tohost": 0x80001000, "cap": 1000})
        receipt = json.loads((self.run_dir / "media.json").read_text(encoding="utf-8"))
        self.assertEqual(receipt["generation"], 1)
        self.assertTrue((self.run_dir / "media.hex").is_file())

    def test_promoted_bun_rootfs_and_openwrt_snapshot_orchestrators(self):
        bun_rootfs = _load_module("build_bun_rootfs", "verif/net/build_bun_rootfs.py")
        inj = _load_module("inject_initramfs_init", "verif/openwrt/inject_initramfs_init.py")
        owrt_snap = _load_module("run_openwrt_snapshot", "verif/openwrt/run_openwrt_snapshot.py")
        ckpt_shards = _load_module("storamic_ckpt_shards", "verif/regress/remote/hyp8/storamic_ckpt_shards.py")

        fake_bun = self.run_dir / "bun-stripped"
        fake_bun.write_bytes(b"\x7fELF-fake-riscv64-bun")
        out_cpio = self.run_dir / "bun-rootfs.cpio"
        summary = bun_rootfs.build_bun_rootfs(
            sysroot=self.run_dir / "no-sysroot",
            bun_bin=fake_bun,
            stage=self.run_dir / "stage",
            out_cpio=out_cpio,
            suites=bun_rootfs.DEFAULT_SUITES,
        )
        self.assertGreater(summary["_cpio_bytes"], 0)
        entries, _ = inj.parse_newc(out_cpio.read_bytes())
        names = {e["name"] for e in entries}
        for expected in (
            "usr/bin/bun",
            "etc/netvalidate/netvalidate.ts",
            "etc/netvalidate/periphcheck.ts",
            "etc/netvalidate/resumecheck.ts",
            "TRAILER!!!",
        ):
            self.assertIn(expected, names)

        parser = owrt_snap.build_parser()
        save_args = parser.parse_args(["save", "owrt-snap-01", "--model", "hyp8-save-r132-01", "--firmware", "snapready01"])
        save_cmd = owrt_snap.build_command(save_args, py="python3")[0]
        self.assertIn("/opt/testharness/runs/hyp8-save-r132-01/output/model/Variane_testharness", save_cmd)
        self.assertIn("/opt/testharness/runs/fw1cpu-snapready01/output/fw_payload.elf", save_cmd)
        self.assertIn("G6LC_OPENWRT_READY\n", save_cmd)
        self.assertIn("+hang_dump=8000", save_cmd)
        self.assertIn("+smt_cyc_progress=500000", save_cmd)
        self.assertEqual(
            snap.make_flags(0, ["+hang_dump=8000", "+stall_census"]),
            [*snap.FLAGS, "+hang_dump=8000", "+stall_census"],
        )

        res_args = parser.parse_args(["resume", "owrt-res-01", "--from", "owrt-snap-01", "--bun-resumecheck"])
        res_cmd = owrt_snap.build_command(res_args, py="python3")[0]
        self.assertIn("--bun-script", res_cmd)
        self.assertTrue(any(arg.endswith("resumecheck.ts") for arg in res_cmd))

        self.assertEqual(
            ckpt_shards.sanitize_remote_path("C:/Program Files/Git/opt/testharness/runs/x"),
            "/opt/testharness/runs/x",
        )
        all_ok, rows = ckpt_shards.aggregate_result_docs(
            [("s1", {"intTag": "hyp8-mc-ckpt-05", "cases": {"flow": {"pass": True}, "boot": {"pass": True}}})],
            "hyp8-mc-ckpt-05",
            expected_cases=["flow", "boot"],
        )
        self.assertTrue(all_ok)
        self.assertEqual(len(rows["flow"]), 1)

    def test_tracedb_ingest_discovers_saved_and_resumed_snapshots(self):
        import sqlite3
        from tracedb import ingest as tdb_ingest

        with tempfile.TemporaryDirectory() as td:
            tmp_dir = Path(td)
            runs_root = tmp_dir / "runs"
            s1 = runs_root / "hyp8-snapshots/owrt-save-ok"
            s1.mkdir(parents=True)
            (s1 / "state.json").write_text(json.dumps({
                "state": "saved",
                "cycle": 123456,
                "identity": {
                    "model_sha256": "aa" * 32,
                    "firmware": "/opt/testharness/runs/fw1cpu-snapready01/output/fw_payload.elf",
                    "flags": ["+tohost_addr=0", "+hang_dump=8000"],
                    "cap": 400000000,
                },
            }), encoding="utf-8")
            (s1 / "run.log").write_text(
                "[cycprog] cyc=50000 hart=0 retired=12000 last_pc=800045fc\n"
                "[snapshot] saved cycle=123456\n",
                encoding="utf-8",
            )
            (s1 / "uart.txt").write_text("G6LC_OPENWRT_READY\n", encoding="utf-8")

            s2 = runs_root / "hyp8-snapshots/owrt-res-ok"
            s2.mkdir(parents=True)
            (s2 / "state.json").write_text(json.dumps({
                "state": "exited",
                "restored_cycle": 123456,
                "rc": 120,
                "identity": {"model_sha256": "aa" * 32, "cap": 400000000},
            }), encoding="utf-8")
            (s2 / "run.log").write_text(
                "[snapshot] restored cycle=123456\n"
                "[pubc] t=131071 st=1 stall_ni=0 ins=1 nct=1 pni=0 wbn=1 nsp=0 sbe=0 lsu_rdy=0\n",
                encoding="utf-8",
            )
            (s2 / "uart.txt").write_text("RESVAL_SUMMARY: pass=5 fail=0\nRESVAL_ALL_PASS\n", encoding="utf-8")

            db_path = tmp_dir / "snap.sqlite"
            old_argv = sys.argv
            try:
                sys.argv = [
                    "ingest.py", "--db", str(db_path), "--runs-root", str(runs_root),
                    "--force", "owrt-save-ok", "hyp8-snapshots/owrt-res-ok",
                ]
                self.assertEqual(tdb_ingest.main(), 0)
            finally:
                sys.argv = old_argv

            con = sqlite3.connect(db_path)
            verdicts = dict(con.execute("SELECT tag, verdict FROM run").fetchall())
            self.assertEqual(verdicts["owrt-save-ok"], "saved")
            self.assertEqual(verdicts["hyp8-snapshots/owrt-res-ok"], "pass")
            etypes = {r[0] for r in con.execute("SELECT etype FROM event").fetchall()}
            self.assertIn("snapshot.saved", etypes)
            self.assertIn("snapshot.restored", etypes)
            self.assertIn("stall.lu_pub", etypes)
            con.close()


if __name__ == "__main__":
    unittest.main()
