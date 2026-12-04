import os, subprocess, sys
plus = "+time_out=800000000 +rvfi_notrace +core_notrace +smt_progress +smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats"
run_tag = "hyp8-netwitness-netbootw10"
cmd = [
    sys.executable, "verif/regress/remote/testharness_proxy.py", "--timeout", "0",
    "py", "--tag", run_tag, "--threads", "1",
    "--env", "HYP8_ALLOW_OVERLAP=1",
    "--env", "HYP8_INT_TAG=hyp8-net-netboot48-irqgate-pgo-build",
    "--env", "HYP8_FW_SHA256=86e2b8210f6718d36fbee55562e81f6eb4c4ef0b16cb850726d72183acba78cb",
    "--env", "HYP8_TOHOST=0",
    "--env", "HYP8_MAX_CYCLES=800000000",
    "--env", f"HYP8_PLUSARGS={plus}",
    "verif/regress/remote/run_hyp8_witness.py",
]
env = dict(os.environ)
env.pop("SSH_AUTH_SOCK", None)
env.pop("SSH_AGENT_PID", None)
print("launch", run_tag)
subprocess.run(cmd, cwd=os.path.abspath("."), env=env, check=False)
