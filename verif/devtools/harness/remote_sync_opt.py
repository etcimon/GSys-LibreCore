#!/usr/bin/env python3
"""Sync current local APU snapshot to isolated /opt/testharness/runs/apu-opt-ab/source
and inspect remote verilator homes."""
import sys, os, shlex
from pathlib import Path

ROOT = Path("/mnt/e/cva6")
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as tp

rem = tp.Remote("ovh_calltorch")
rem.start_master()
files = tp.apu_leaf_sources(ROOT, include_tools=True)
manifest_mod = tp._apu_source_manifest()
local = manifest_mod.manifest(ROOT, "dev", None, files=files)
tool_env, compiler_id = tp.apu_repository_tool_env(local["sources"], "/opt/testharness/runs/apu-opt-ab")
print(f"Snapshot files={len(files)} sourceSha256={local['sourceSha256'][:12]}")
print(f"Expected APU_VERILATOR_HOME={tool_env['APU_VERILATOR_HOME']}")
print(f"Expected compiler_id={compiler_id}")

rundir = "/opt/testharness/runs/apu-opt-ab"
src = f"{rundir}/source"
flist = Path("/tmp/apu_opt_ab_files.txt")
flist.write_text("".join(f"{p}\n" for p in files))

rem.run(f"mkdir -p {shlex.quote(src)} {shlex.quote(rundir + '/builds')} {shlex.quote(rundir + '/logs')}")
prev = rem.out(
    f"ls -1dt {shlex.quote(tp.REMOTE_ROOT)}/runs/apu-leaf-*/source 2>/dev/null | head -1"
).strip()
print(f"link_dest={prev}")
rem.push_tree(ROOT, flist, src, link_dest=prev or None)
rem.run(f"printf '%s\\n' {shlex.quote(compiler_id)} > {shlex.quote(rundir + '/verilator-source.id')}")
out = rem.out(
    f"ls -la {shlex.quote(tool_env['APU_VERILATOR_HOME'])} 2>&1 || true; "
    f"echo '=== check pgo.json ==='; "
    f"cat {shlex.quote(tool_env['APU_VERILATOR_HOME'] + '/pgo.json')} 2>/dev/null || true"
)
print(out)
