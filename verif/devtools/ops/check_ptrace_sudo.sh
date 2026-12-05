echo scope=$(cat /proc/sys/kernel/yama/ptrace_scope 2>/dev/null)
sudo -n true >/dev/null 2>&1; echo sudo_rc=$?
