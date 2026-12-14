#!/usr/bin/env python3
"""Manual apu-leaf launcher: replicates cmd_apu_leaf but replaces the
rsync-dependent push_tree with cp -a of the previous leaf snapshot +
base64 delta push (rsync is absent on this Windows host).

Usage: python launch_leaf3.py [--dry-run]
"""
import hashlib
import json
import os
import sys
import time
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'verif' / 'regress' / 'remote'))
import testharness_proxy as thp

ROOT = Path(__file__).resolve().parents[3]
PREV_TAG = 'apu-leaf-20261214T024443-4b7c9531822c'
STAGES = 'top,bridge,perf'
SUITE_TIMEOUT = 21600
EXTRA_ENV = {
    'APU_TOOL_SETUP_TIMEOUT': '7200',
    'APU_SIM_BUILD_TIMEOUT': '3600',
    'APU_SIM_TRAIN_TIMEOUT': '900',
    'APU_SIM_PGO_TIMEOUT': '7200',
}
DRY = '--dry-run' in sys.argv


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    rem = thp.Remote('ovh_calltorch')
    try:
        # 1. snapshot file list + hashes (same surfaces as cmd_apu_leaf)
        files = thp.apu_leaf_sources(ROOT, include_tools=True)
        manifest_mod = thp._apu_source_manifest()
        local = manifest_mod.manifest(ROOT, STAGES, None, files=files)
        sources: dict = local['sources']
        tag = f"apu-leaf-{datetime.now().strftime('%Y%m%dT%H%M%S')}-{os.urandom(6).hex()}"
        rundir = f"{thp.REMOTE_ROOT}/runs/{tag}"
        source_dir = f"{rundir}/source"
        print(f"tag={tag} files={len(files)} sha={local['sourceSha256'][:16]}")

        # 2. local bookkeeping dir
        dest = ROOT / 'remote-runs' / tag
        dest.mkdir(parents=True, exist_ok=False)
        (dest / 'snapshot-files.txt').write_text(''.join(f'{p}\n' for p in files))
        (dest / 'snapshot.sha256').write_text(
            ''.join(f'{digest}  {path}\n' for path, digest in
                    sorted(sources.items()) if digest))
        (dest / 'source-local.json').write_text(json.dumps(local, indent=2) + '\n')

        # 3. toolchain env + compiler id (pure local)
        tool_env, compiler_id = thp.apu_repository_tool_env(sources, rundir)
        leaf_env = dict(EXTRA_ENV)
        leaf_env.update(tool_env)
        leaf_env['APU_SIM_SOURCE_ID'] = local['sourceSha256']
        print('compiler_id:', compiler_id[:24], 'home:', tool_env['APU_VERILATOR_HOME'][-40:])

        if DRY:
            print('dry-run: would push', len(files), 'files; env=', leaf_env)
            return 0

        # 4. remote dirs + cp -a previous leaf source as basis
        prev_src = f"{thp.REMOTE_ROOT}/runs/{PREV_TAG}/source"
        rem.run(f"mkdir -p {thp.shlex.quote(rundir)} && "
                f"cp -a {thp.shlex.quote(prev_src)} {thp.shlex.quote(source_dir)}",
                timeout=600, heartbeat=False)
        rem.push(dest / 'snapshot-files.txt', f"{rundir}/snapshot-files.txt")
        rem.push(dest / 'snapshot.sha256', f"{rundir}/snapshot.sha256")

        # 5. delta vs previous leaf snapshot: changed/added/deleted
        prev_sha = {}
        prev_local = ROOT / 'remote-runs' / PREV_TAG / 'snapshot.sha256'
        for line in prev_local.read_text().splitlines():
            digest, _, path = line.partition('  ')
            if path:
                prev_sha[path] = digest
        changed = [p for p, d in sources.items()
                   if d and prev_sha.get(p) != d]
        added = [p for p in changed if p not in prev_sha]
        deleted = [p for p in prev_sha if p not in sources]
        print(f"delta: {len(changed)} changed ({len(added)} new), "
              f"{len(deleted)} deleted vs {PREV_TAG}")

        # delete removed files remotely (break nothing else)
        if deleted:
            rm = ' '.join(thp.shlex.quote(f"{source_dir}/{p}") for p in deleted)
            rem.run(f"rm -f {rm}", timeout=120, heartbeat=False)

        # push changed files (cp -a gave independent inodes -> in-place ok)
        t0 = time.time()
        for i, rel in enumerate(changed):
            rem.push(ROOT / rel, f"{source_dir}/{rel}")
            if (i + 1) % 100 == 0:
                print(f"  pushed {i+1}/{len(changed)} ({time.time()-t0:.0f}s)")
        print(f"delta push done: {len(changed)} files in {time.time()-t0:.0f}s")

        # 6. verify every file by sha256 + chmod
        rem.run(f"cd {thp.shlex.quote(source_dir)} && "
                f"sha256sum --quiet -c {thp.shlex.quote(rundir + '/snapshot.sha256')} && "
                f"find . -name '*.sh' -exec chmod u+x {{}} +",
                timeout=900, heartbeat=False)
        print('remote sha256 verify: OK')

        # 7. compiler id + remote host probe
        rem.run(f"printf '%s\\n' {thp.shlex.quote(compiler_id)} > "
                f"{thp.shlex.quote(rundir + '/verilator-source.id')}")
        verilator = leaf_env['APU_VERILATOR_HOME'] + '/bin/verilator'
        yosys = thp.remote_yosys(thp.REMOTE_ROOT)
        probe = (
            f"{thp.env_prefix()} "
            "printf 'nproc=%s\\n' \"$(nproc)\"; "
            "printf 'loadavg=%s\\n' \"$(cut -d' ' -f1-3 /proc/loadavg)\"; "
            "printf 'mem_available_kib=%s\\n' \"$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)\"; "
            "printf 'uname=%s\\n' \"$(uname -a)\"; "
            "printf 'date_utc=%s\\n' \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"; "
            f"printf 'verilator=%s\\n' \"$({thp.shlex.quote(verilator)} --version 2>/dev/null)\"; "
            f"printf 'yosys=%s\\n' \"$(if [ -x {thp.shlex.quote(yosys)} ]; then {thp.shlex.quote(yosys)} -V; else true; fi 2>/dev/null | head -1)\"; "
            "printf 'riscv_gcc=%s\\n' \"$(riscv-none-elf-gcc --version 2>/dev/null | head -1)\"; "
            "printf 'gxx=%s\\n' \"$(g++ --version 2>/dev/null | head -1)\"; "
            "printf 'python3=%s\\n' \"$(python3 --version 2>&1)\""
        )
        remote_host: dict = {}
        for line in rem.out(probe).splitlines():
            key, sep, value = line.partition('=')
            if sep:
                remote_host[key.strip()] = value.strip()
        remote_host['leafEnv'] = leaf_env
        (dest / 'remote-host.json').write_text(json.dumps(remote_host, indent=2) + '\n')

        # 8. launch detached
        script = thp.apu_leaf_launch_script(
            source_dir, rundir, STAGES, SUITE_TIMEOUT, tag, leaf_env, verilator)
        rem.run(script, timeout=120, heartbeat=False)
        print(f"launched {tag} (stages={STAGES}, suite_timeout={SUITE_TIMEOUT})")
        print(f"collect: python testharness_proxy.py apu-leaf-collect {tag}")
        thp._apu_leaf_provisional(dest, tag, STAGES.split(','), local,
                                  remote_host, 'detached; collect later', leaf_env)
        return 4
    finally:
        rem.close()


if __name__ == '__main__':
    sys.exit(main())
