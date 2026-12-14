#!/usr/bin/env python3
"""Resume the leaf-3 launch after the base64 delta push was interrupted:
tar-stream the remaining changed files into the existing source_dir,
verify sha256, write ids, launch detached.

Tag is fixed to the interrupted run so the local bookkeeping dir matches.
"""
import hashlib
import json
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'verif' / 'regress' / 'remote'))
import testharness_proxy as thp

ROOT = Path(__file__).resolve().parents[3]
TAG = 'apu-leaf-20261214T033837-23b54432c655'
PREV_TAG = 'apu-leaf-20261214T024443-4b7c9531822c'
STAGES = 'top,bridge,perf'
SUITE_TIMEOUT = 21600
EXTRA_ENV = {
    'APU_TOOL_SETUP_TIMEOUT': '7200',
    'APU_SIM_BUILD_TIMEOUT': '3600',
    'APU_SIM_TRAIN_TIMEOUT': '900',
    'APU_SIM_PGO_TIMEOUT': '7200',
}


def main() -> int:
    rem = thp.Remote('ovh_calltorch')
    try:
        dest = ROOT / 'remote-runs' / TAG
        assert dest.is_dir(), f'missing local bookkeeping {dest}'
        local = json.loads((dest / 'source-local.json').read_text())
        sources: dict = local['sources']
        rundir = f"{thp.REMOTE_ROOT}/runs/{TAG}"
        source_dir = f"{rundir}/source"

        # recompute the same delta vs the previous leaf
        prev_sha = {}
        for line in (ROOT / 'remote-runs' / PREV_TAG / 'snapshot.sha256'
                     ).read_text().splitlines():
            digest, _, path = line.partition('  ')
            if path:
                prev_sha[path] = digest
        changed = sorted(p for p, d in sources.items()
                         if d and prev_sha.get(p) != d)
        deleted = [p for p in prev_sha if p not in sources]
        print(f'resuming {TAG}: {len(changed)} changed, {len(deleted)} deleted')

        # tar-stream changed files in one ssh transfer
        with tempfile.NamedTemporaryFile(suffix='.tar', delete=False) as tf:
            tarpath = Path(tf.name)
        try:
            with tarfile.open(tarpath, 'w:gz') as tar:
                for rel in changed:
                    tar.add(ROOT / rel, arcname=rel, recursive=False)
            size = tarpath.stat().st_size
            print(f'tarball: {size/1e6:.1f} MB, {len(changed)} files')
            ssh_cmd = [*thp.SSH_BIN, *rem._muxless_opts(), "-T", rem.host,
                       f"tar -xzf - -C {thp.shlex.quote(source_dir)}"]
            with open(tarpath, 'rb') as f:
                proc = subprocess.run(ssh_cmd, stdin=f, check=False)
            if proc.returncode != 0:
                print(f'tar extract failed rc={proc.returncode}', file=sys.stderr)
                return 1
        finally:
            tarpath.unlink(missing_ok=True)

        if deleted:
            rm = ' '.join(thp.shlex.quote(f"{source_dir}/{p}") for p in deleted)
            rem.run(f"rm -f {rm}", timeout=120, heartbeat=False)

        # verify every file by sha256 + chmod
        rem.run(f"cd {thp.shlex.quote(source_dir)} && "
                f"sha256sum --quiet -c {thp.shlex.quote(rundir + '/snapshot.sha256')} && "
                f"find . -name '*.sh' -exec chmod u+x {{}} +",
                timeout=900, heartbeat=False)
        print('remote sha256 verify: OK')

        # toolchain env + compiler id (pure local recompute)
        tool_env, compiler_id = thp.apu_repository_tool_env(sources, rundir)
        leaf_env = dict(EXTRA_ENV)
        leaf_env.update(tool_env)
        leaf_env['APU_SIM_SOURCE_ID'] = local['sourceSha256']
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

        script = thp.apu_leaf_launch_script(
            source_dir, rundir, STAGES, SUITE_TIMEOUT, TAG, leaf_env, verilator)
        rem.run(script, timeout=120, heartbeat=False)
        print(f'launched {TAG} (stages={STAGES}, suite_timeout={SUITE_TIMEOUT})')
        print(f'collect: python testharness_proxy.py apu-leaf-collect {TAG}')
        thp._apu_leaf_provisional(dest, TAG, STAGES.split(','), local,
                                  remote_host, 'detached; collect later', leaf_env)
        return 4
    finally:
        rem.close()


if __name__ == '__main__':
    sys.exit(main())
