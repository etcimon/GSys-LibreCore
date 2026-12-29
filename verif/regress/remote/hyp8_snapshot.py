#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Start, resume or inspect detached Hyp8 runs through testharness_proxy."""
import argparse
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time


FORMAT = "hyp8-verilated-v1"
FLAGS = ["+tohost_addr=0", "+debug_disable", "+rvfi_notrace", "+core_notrace"]
MEDIA_FORMAT = "g6lc-storamic-flash-hex64-v1"
SAFE_DEST_RE = re.compile(r"/[A-Za-z0-9_./-]{1,120}")


SAFE_FLAG_RE = re.compile(r"\+[A-Za-z0-9_.-]{1,64}(?:=[A-Za-z0-9_./:-]{1,120})?")


def make_flags(tohost=0, extra_flags=None, cap=None):
    base = list(FLAGS) if not tohost else [
        f"+tohost_addr={tohost:#x}", "+debug_disable", "+rvfi_notrace", "+core_notrace"
    ]
    window = {}
    for fl in extra_flags or ():
        if not SAFE_FLAG_RE.fullmatch(fl):
            raise ValueError(f"invalid simulator plusarg: {fl}")
        key, _, value = fl.partition("=")
        if key in ("+rvfi_trace_lo", "+rvfi_trace_hi"):
            if key in window or not value.isdecimal():
                raise ValueError(f"expected one decimal cycle for {key}")
            window[key] = int(value)
        if fl not in base:
            base.append(fl)
    if window:
        if len(window) != 2 or not 0 <= window["+rvfi_trace_lo"] <= window["+rvfi_trace_hi"] < (
                cap if cap is not None else 2**32):
            raise ValueError("RVFI requires both bounds with 0 <= lo <= hi < cap")
        if any(fl.startswith("+rvfi_notrace") for fl in extra_flags):
            raise ValueError("explicit +rvfi_notrace conflicts with RVFI window")
        # The RTL tests +rvfi_notrace before checking the cycle limits.
        base.remove("+rvfi_notrace")
        if "+rvfi_cycle_stamp" not in base:
            base.append("+rvfi_cycle_stamp")
    return base


def format_bun_script(script_text, dest="/tmp/g6lc_resume_script.ts"):
    """Frame a TypeScript file as a POSIX shell heredoc + bun invocation for console.in."""
    if not SAFE_DEST_RE.fullmatch(dest) or ".." in dest:
        raise ValueError(f"unsafe guest script destination: {dest}")
    body = script_text.replace("\r\n", "\n")
    if not body.endswith("\n"):
        body += "\n"
    delim = "__G6LC_BUN_SCRIPT_EOF__"
    if delim in body:
        suffix = hashlib.sha256(body.encode("utf-8")).hexdigest()[:12].upper()
        delim = f"__G6LC_BUN_EOF_{suffix}__"
    if delim in body:
        raise ValueError("cannot choose unambiguous heredoc delimiter for bun script")
    return f"cat <<'{delim}' > {dest}\n{body}{delim}\n/usr/bin/bun {dest}\n"


def firmware_succeeded(text, rc):
    """True for normal HTIF exit 0 or MC boot-hold exit 125 with program exit code 0."""
    if "cycle budget reached" in text or "%Error" in text:
        return False
    if rc == 0 and re.search(r"\*\*\* SUCCESS \*\*\* \(tohost = 0\) after \d+ cycles\s*$", text, re.M):
        return True
    held_125 = (
        re.search(r"\*\*\* FAILED \*\*\* \(tohost = 125\) after \d+ cycles\s*$", text, re.M)
        and "*** [mc_verdict] HELD:" in text
        and "*** [mc_verdict] program exit code 0" in text
        and "exit code 126" not in text
        and "exit code 127" not in text
    )
    return bool(held_125)


def pin(source, destination, executable=False):
    """Independent files: an in-place relink must not mutate a saved run."""
    with Path(source).open("rb") as src, destination.open("xb") as dst:
        shutil.copyfileobj(src, dst, 1024 * 1024)
        dst.flush()
        os.fsync(dst.fileno())
    destination.chmod(0o500 if executable else 0o400)
    return str(destination)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def publish(path, data):
    temp = path.with_suffix(".tmp")
    with temp.open("x") as f:
        json.dump(data, f, indent=2)
        f.flush()
        os.fsync(f.fileno())
    temp.replace(path)


def verify(snapshot, identity):
    receipt = json.loads((snapshot / "checkpoint.json").read_text())
    if receipt["identity"] != identity:
        raise ValueError("model, firmware or run configuration changed")
    image = snapshot / "snapshot.bin"
    if image.stat().st_size != receipt["bytes"] or digest(image) != receipt["sha256"]:
        raise ValueError("snapshot size or digest mismatch")
    with image.open("rb") as f:
        f.seek(16)
        if int.from_bytes(f.read(8), sys.byteorder) != receipt["cycle"]:
            raise ValueError("snapshot cycle mismatch")
    return receipt["cycle"]


def seal(directory, identity, trigger):
    partial = directory / "snapshot.part"
    with partial.open("r+b") as f:
        if f.read(16) != b"verilatorsave02\n":
            raise ValueError("unsupported Verilator stream")
        cycle = int.from_bytes(f.read(8), sys.byteorder)
        f.seek(-8, 2)
        if f.read() != b"vltsaved":
            raise ValueError("missing snapshot trailer")
        os.fsync(f.fileno())
    with (directory / "run.log").open("rb") as log:
        log.seek(max(0, log.seek(0, 2) - 65536))
        if f"[snapshot] saved cycle={cycle}\n".encode() not in log.read():
            raise ValueError("missing completed save")
    if not 0 < cycle < identity["cap"] or (trigger.get("cycle") not in (None, cycle)):
        raise ValueError("unexpected save cycle")
    if "marker" in trigger:
        with (directory / "uart.txt").open("rb") as uart:
            marker = trigger["marker"].encode()
            uart.seek(-len(marker), 2)
            if uart.read() != marker:
                raise ValueError("UART marker mismatch")
    image = directory / "snapshot.bin"
    partial.rename(image)
    receipt = dict(identity=identity, cycle=cycle, trigger=trigger,
                   bytes=image.stat().st_size, sha256=digest(image))
    publish(directory / "checkpoint.json", receipt)
    return cycle


def check_uart_assertions(job, uart_path=Path("uart.txt")):
    req = job.get("require_uart")
    forbid = job.get("forbid_uart")
    if not req and not forbid:
        return
    uart_text = uart_path.read_text(errors="replace") if uart_path.is_file() else ""
    if req and req not in uart_text:
        raise ValueError(f"missing required UART marker: {req!r}")
    if forbid and forbid in uart_text:
        raise ValueError(f"forbidden UART marker executed (boot was not skipped): {forbid!r}")


def seal_media_export(run, text, metadata):
    result = re.search(r"STORAMIC_CKPT_STATE final (.*)", text)
    if not result:
        raise ValueError("missing STORAMIC_CKPT_STATE final line")
    state = dict(re.findall(r"(\w+)=(\w+)", result[1]))
    required = dict(initialized="1", locked="0", valid="1", busy="0", error="0",
                    rec_failed="0", rec_active="0", policy_ready="1", errors="000",
                    providers="1f", present="1")
    if not required.items() <= state.items() or int(state["done"]) < 1:
        raise ValueError("invalid native checkpoint state")
    generation = int(state["generation"])
    match = re.search(r"STORAMIC_MEDIA_EXPORT v1 image=(\d+) flash=(\d+) generation=(\d+)", text)
    if not match or not generation or generation != int(match[3]):
        raise ValueError("missing committed generation")
    image = run / "media.part"
    if image.stat().st_size != int(match[2]) // 8 * 17:
        raise ValueError("incomplete flash dump")
    with image.open("r+b") as f:
        os.fsync(f.fileno())
    image.rename(run / "media.hex")
    publish(run / "media.json", dict(
        format=MEDIA_FORMAT, image=int(match[1]), flash=int(match[2]),
        generation=generation, sha256=digest(run / "media.hex"), **metadata))
    publish(run / "state.json", dict(state="exported", generation=generation, **metadata))


def snap_to_media_worker(job, run, parent):
    """Resume an archived live snapshot to commit Storamic SAVE and export media.hex."""
    original = json.loads((parent / "checkpoint.json").read_text())["identity"]
    model, firmware, saved_cap = (original[k] for k in ("model", "firmware", "cap"))
    flags = original.get("flags", FLAGS)
    identity = dict(format=FORMAT, model=model, firmware=firmware, cap=saved_cap,
                    model_sha256=digest(Path(model)), firmware_sha256=digest(Path(firmware)),
                    flags=flags, threads=2)
    cycle = verify(parent, identity)
    with open(model, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as binary:
        if binary.find(b"STORAMIC_MEDIA_EXPORT") < 0:
            raise ValueError("snapshot model lacks Storamic media export (rebuild with HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_MEDIA=1)")
    pinned_fw = Path(pin(firmware, run / "firmware.elf"))
    tohost = job["tohost"]
    cap = job["cap"]
    if cap <= cycle:
        raise ValueError(f"cap ({cap}) must exceed snapshot cycle ({cycle})")
    with Path("console.in").open("xb") as f:
        f.write(job["input"].encode("utf-8"))
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LD_LIBRARY_PATH", "HOME")}
    env.update(G6LC_SIM_THREADS="2", G6LC_RESTORE=str(parent / "snapshot.bin"),
               G6LC_EXPECT_CYCLE=str(cycle))
    run_flags = [f for f in flags if not f.startswith("+tohost_addr=")]
    command = [model, f"+tohost_addr={tohost:#x}", *run_flags, "+storamic_ckpt_report",
               "+media_export", f"+max-cycles={cap}", f"+time_out={cap}", str(pinned_fw)]
    metadata = dict(model_sha256=identity["model_sha256"], firmware_sha256=digest(pinned_fw),
                    tohost=tohost, cap=cap, source_snapshot=job["resume"], source_cycle=cycle)
    with Path("run.log").open("xb") as log:
        proc = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT)
        publish(Path("state.json"), dict(state="running", pid=proc.pid, **metadata))
        rc = proc.wait()
    text = Path("run.log").read_text(errors="replace")
    if f"[snapshot] restored cycle={cycle}\n" not in text or not firmware_succeeded(text, rc):
        raise ValueError(f"snapshot-to-media run failed (rc={rc})")
    seal_media_export(run, text, metadata)


def worker(job):
    run = Path.cwd()
    parent = run.parent / job["resume"] if job.get("resume") else None
    if job["action"] == "snap-to-media":
        return snap_to_media_worker(job, run, parent)
    if job["action"].startswith("media-"):
        return media_worker(job, run, parent)
    if parent:
        original = json.loads((parent / "checkpoint.json").read_text())["identity"]
        model, firmware, cap = (original[k] for k in ("model", "firmware", "cap"))
        flags = original.get("flags", FLAGS)
    else:
        model = pin(job["model"], run / "model", executable=True)
        firmware = pin(job["firmware"], run / "firmware.elf")
        cap = job["cap"]
        flags = make_flags(job.get("tohost", 0), job.get("extra_flags"), cap)
    identity = dict(format=FORMAT, model=model, firmware=firmware, cap=cap,
                    model_sha256=digest(Path(model)), firmware_sha256=digest(Path(firmware)),
                    flags=flags, threads=2)
    env = {k: v for k, v in os.environ.items() if k in ("PATH", "LD_LIBRARY_PATH", "HOME")}
    env["G6LC_SIM_THREADS"] = "2"
    if parent:
        cycle = verify(parent, identity)
        env.update(G6LC_RESTORE=str(parent / "snapshot.bin"), G6LC_EXPECT_CYCLE=str(cycle))
        with Path("console.in").open("xb") as f:
            f.write(job["input"].encode("utf-8"))
    else:
        with open(model, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as binary:
            if binary.find(b"G6LC_SAVE_UART") < 0:
                raise ValueError("model lacks snapshot support (MC builds enable it by default; rebuild with HYP8_BUILD_SNAPSHOT=1 otherwise)")
        trigger = job["trigger"]
        if "cycle" in trigger:
            env["G6LC_SAVE_CYCLE"] = str(trigger["cycle"])
        else:
            env["G6LC_SAVE_UART"] = trigger["marker"]
    command = [model, *flags, f"+max-cycles={cap}", f"+time_out={cap}", firmware]
    with Path("run.log").open("xb") as log:
        proc = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT)
        state = dict(state="running", pid=proc.pid, identity=identity)
        publish(Path("state.json"), state)
        if parent:
            ack = f"[snapshot] restored cycle={cycle}\n".encode()
            with Path("run.log").open("rb") as reader:
                while True:
                    status = proc.poll()
                    chunk = reader.read(1024 * 1024)
                    if ack in chunk:
                        break
                    if status is not None and len(chunk) < 1024 * 1024:
                        raise RuntimeError(f"restore not acknowledged; simulator exited {status}")
                    reader.seek(max(0, reader.tell() - len(ack)))
                    time.sleep(1)
            # A UART-driven campaign may stop the worker immediately after
            # its guest verdict. Preserve restore provenance before waiting.
            publish(Path("state.json"), dict(state, state="restored", cycle=cycle,
                                             restored_cycle=cycle))
        rc = proc.wait()
    if not parent:
        if rc != 75:
            raise RuntimeError(f"no checkpoint; simulator exited {rc}")
        cycle = seal(run, identity, trigger)
        result = dict(state="saved", cycle=cycle)
    else:
        result = dict(state="exited", restored_cycle=cycle, rc=rc, identity=identity)
    publish(Path("state.json"), result)


def media_worker(job, run, parent):
    """Cold recovery via the RTL media scanner on any compatible (fixed-RTL) model."""
    model = pin(job["model"], run / "model", executable=True)
    with open(model, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as binary:
        if binary.find(b"STORAMIC_MEDIA_IMPORT") < 0:
            raise ValueError("rebuild with HYP8_STORAMIC_CKPT=1 HYP8_STORAMIC_MEDIA=1")
    flags = ["+debug_disable", "+core_notrace", "+rvfi_notrace", "+storamic_ckpt_report"]
    env = dict(PATH=os.environ["PATH"], G6LC_SIM_THREADS="2")
    for k in ("LD_LIBRARY_PATH", "HOME"):
        if k in os.environ:
            env[k] = os.environ[k]
    if parent:
        receipt = json.loads((parent / "media.json").read_text())
        if receipt["format"] != MEDIA_FORMAT:
            raise ValueError("unknown Storamic format")
        firmware = parent / "firmware.elf"
        image = parent / "media.hex"
        if digest(firmware) != receipt["firmware_sha256"] or digest(image) != receipt["sha256"]:
            raise ValueError("changed firmware or Storamic media")
        os.symlink(image, run / "media.hex")
        flags += ["+media_import", "+ckpt_preload_max=0",
                  f"+media_image_bytes={receipt['image']}", f"+media_flash_bytes={receipt['flash']}"]
        tohost = receipt["tohost"]
        if job.get("input"):
            with Path("console.in").open("xb") as f:
                f.write(job["input"].encode("utf-8"))
            env["G6LC_CONSOLE_IN"] = "1"
    else:
        firmware = Path(pin(job["firmware"], run / "firmware.elf"))
        flags.append("+media_export")
        tohost = job["tohost"]
    cap = job["cap"]
    command = [model, *flags, f"+tohost_addr={tohost:#x}", f"+max-cycles={cap}",
               f"+time_out={cap}", str(firmware)]
    metadata = dict(model_sha256=digest(Path(model)), firmware_sha256=digest(firmware),
                    tohost=tohost, cap=cap)
    with Path("run.log").open("xb") as log:
        proc = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT, env=env)
        publish(Path("state.json"), dict(state="running", pid=proc.pid, **metadata))
        rc = proc.wait()
    text = Path("run.log").read_text(errors="replace")
    if not firmware_succeeded(text, rc):
        raise ValueError(f"native checkpoint firmware failed (rc={rc})")
    if parent:
        result = re.search(r"STORAMIC_CKPT_STATE final (.*)", text)
        if not result:
            raise ValueError("missing STORAMIC_CKPT_STATE final line")
        state = dict(re.findall(r"(\w+)=(\w+)", result[1]))
        required = dict(initialized="1", locked="0", valid="1", busy="0", error="0",
                        rec_failed="0", rec_active="0", policy_ready="1", errors="000",
                        providers="1f", present="1")
        if not required.items() <= state.items() or int(state["done"]) < 1:
            raise ValueError("invalid native checkpoint state")
        generation = int(state["generation"])
        expected = f"STORAMIC_MEDIA_IMPORT v1 image={receipt['image']} flash={receipt['flash']}"
        if expected not in text or "[preload] ckpt boot_ready load" in text or generation != receipt["generation"]:
            raise ValueError("native recovery or generation mismatch")
        check_uart_assertions(job)
        publish(Path("state.json"), dict(state="recovered", generation=generation,
                                         producer_model_sha256=receipt["model_sha256"], **metadata))
        return
    seal_media_export(run, text, metadata)


def tag(value):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}", value):
        raise argparse.ArgumentTypeError("invalid run tag")
    return value


def resolve_console_input(args, parser):
    chunks = []
    if getattr(args, "line", None) is not None:
        chunks.append(args.line + "\n")
    bun_script = getattr(args, "bun_script", None)
    if bun_script is not None:
        p = Path(bun_script)
        if not p.is_file():
            parser.error(f"--bun-script file not found: {bun_script}")
        chunks.append(format_bun_script(p.read_text(encoding="utf-8"), args.script_dest))
    return "".join(chunks)


def main():
    import testharness_proxy as proxy

    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    save = actions.add_parser("save")
    resume = actions.add_parser("resume")
    send = actions.add_parser("send")
    status = actions.add_parser("status")
    export = actions.add_parser("media-save", help="export native Storamic flash after firmware SAVE")
    snap_export = actions.add_parser(
        "snap-to-media",
        help="resume a live snapshot to commit Storamic SAVE and export portable media.hex")
    recover = actions.add_parser(
        "media-restore",
        help="resume committed Storamic media on a rebuilt/fixed-RTL model (skipping boot)")
    for sub in (save, resume, send, status, export, snap_export, recover):
        sub.add_argument("tag", type=tag)
    for sub in (save, export, recover):
        sub.add_argument("--model", required=True, help="absolute remote executable path")
    for sub in (save, export):
        sub.add_argument("--firmware", required=True, help="absolute remote firmware ELF")
    for sub in (export, snap_export, recover):
        sub.add_argument("--cap", type=int, default=12000000)
    for sub in (snap_export, recover):
        sub.add_argument("--from", dest="resume", type=tag, required=True)
    for sub in (export, snap_export):
        sub.add_argument("--tohost", type=lambda x: int(x, 0), required=True)
    save.add_argument("--tohost", type=lambda x: int(x, 0), default=0,
                      help="optional HTIF tohost address armed inside the saved model")
    save.add_argument("--cap", type=int, default=2000000000)
    save.add_argument("--extra-flag", dest="extra_flags", action="append", default=[],
                      help="additional allowlisted +plusarg recorded in snapshot identity (repeatable)")
    mode = save.add_mutually_exclusive_group(required=True)
    mode.add_argument("--marker")
    mode.add_argument("--cycle", type=int)
    resume.add_argument("--from", dest="resume", type=tag, required=True)
    for sub in (resume, recover):
        sub.add_argument("--line", help="console line injected on resume")
        sub.add_argument("--bun-script", help="local TypeScript file uploaded to console.in and run via /usr/bin/bun")
        sub.add_argument("--script-dest", default="/tmp/g6lc_resume_script.ts",
                         help="guest destination path for --bun-script")
    snap_export.add_argument("--line", default="SAVE",
                             help="console command sent to the restored snapshot to trigger Storamic SAVE")
    recover.add_argument("--require-uart", help="require this UART substring after recovery")
    recover.add_argument("--forbid-uart", help="fail if this cold-boot UART substring appears on recovery")
    recover.add_argument("--require-skip-boot", action="store_true",
                         help="shortcut for --require-uart G6LC_SKIP_BOOT_RESUMED --forbid-uart G6LC_BOOT_DONE")
    send.add_argument("line", nargs="?", help="console line to append")
    send.add_argument("--bun-script", help="local TypeScript file appended to console.in and run via /usr/bin/bun")
    send.add_argument("--script-dest", default="/tmp/g6lc_resume_script.ts")
    args = parser.parse_args()
    if args.action == "send" and args.line is None and args.bun_script is None:
        parser.error("send requires either a console line or --bun-script")
    if args.action == "media-restore" and args.require_skip_boot:
        args.require_uart = args.require_uart or "G6LC_SKIP_BOOT_RESUMED"
        args.forbid_uart = args.forbid_uart or "G6LC_BOOT_DONE"
    job = vars(args).copy()
    if "model" in job:
        if not all(job[k].startswith("/") for k in ("model", "firmware") if k in job and job[k] is not None):
            parser.error("paths must be absolute remote paths")
    if "cap" in job and args.cap is not None:
        # rvfi_tracer.SIM_FINISH is an unsigned 32-bit plusarg.
        if not 11 < args.cap <= 2**32 - 1:
            parser.error("invalid absolute cycle cap")
    if args.action in ("media-save", "snap-to-media") and not 0 < args.tohost < 2**64:
        parser.error("native recovery requires a firmware tohost address")
    if args.action == "save" and not 0 <= args.tohost < 2**64:
        parser.error("invalid tohost address")
    if args.action == "save":
        try:
            make_flags(args.tohost, args.extra_flags, args.cap)
        except ValueError as exc:
            parser.error(str(exc))
        if args.cycle is not None:
            if not 10 < args.cycle < args.cap:
                parser.error("cycle must follow reset and precede cap")
            job["trigger"] = {"cycle": args.cycle}
        elif args.marker and len(args.marker.encode()) <= 512:
            job["trigger"] = {"marker": args.marker}
        else:
            parser.error("provide a nonempty UART marker up to 512 bytes")
    if args.action in ("send", "resume", "media-restore", "snap-to-media"):
        job["input"] = resolve_console_input(args, parser)
        job.pop("bun_script", None)
        job.pop("script_dest", None)
    remote = proxy.Remote(proxy.HOST)
    root = proxy.REMOTE_ROOT + "/runs/hyp8-snapshots"
    directory = root + "/" + args.tag
    cd = "set -e; cd " + shlex.quote(directory) + "; "
    remote.start_master()
    try:
        if args.action == "status":
            remote.run(cd + "cat state.json; echo; for f in run.log uart.txt; do "
                       "if test -f \"$f\"; then tail -c 2048 \"$f\"; fi; done")
        elif args.action == "send":
            remote.run(cd + "test -f console.in; grep -q '\"state\": \"restored\"' state.json; "
                       "printf %s " + shlex.quote(job["input"]) + " >>console.in")
        else:
            remote.run("umask 077; mkdir -p " + shlex.quote(root) + " && mkdir " +
                       shlex.quote(directory))
            remote.push(Path(__file__).resolve(), directory + "/worker.py")
            payload = shlex.quote(json.dumps(job))
            remote.run(cd + f"(umask 077; nohup setsid python3 worker.py --worker {payload} "
                       "</dev/null >worker.log 2>&1 &)")
            print("Submitted:", directory)
    finally:
        remote.close()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--worker"]:
        try:
            worker(json.loads(sys.argv[2]))
        except Exception as exc:
            # A failed save (including a boot panic) has no checkpoint.json.
            # Keep the running worker's identity for trace attribution.
            path = Path("state.json")
            state = json.loads(path.read_text()) if path.is_file() else {}
            publish(path, dict(state, state="error", error=str(exc)))
            raise
    else:
        main()
