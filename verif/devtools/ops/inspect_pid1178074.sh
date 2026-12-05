echo cwd=$(readlink /proc/1178074/cwd)
echo exe=$(readlink /proc/1178074/exe)
tr '\0' '\n' </proc/1178074/cmdline
echo environ;tr '\0' '\n' </proc/1178074/environ|grep -E 'TAG|RUN|OUTPUT'|head
ls -ld /proc/1178074/cwd /opt/testharness/runs/*mini64* 2>/dev/null
