echo files; ls -lh /opt/testharness/smt2pkg/*mini* /opt/testharness/smt2pkg/minird-work/* 2>/dev/null | head -80
echo cpio-list; for f in /opt/testharness/smt2pkg/*.cpio /opt/testharness/smt2pkg/minird-work/*.cpio; do [ -f "$f" ] && { echo ===$f; cpio -it < "$f" 2>/dev/null | head -30; }; done
echo worktree; find /opt/testharness/smt2pkg/minird-work -maxdepth 3 -type f -o -type l 2>/dev/null | head -80
for x in /opt/testharness/smt2pkg/minird-work/bin/sh /opt/testharness/smt2pkg/minird-work/bin/busybox /opt/testharness/smt2pkg/minird-work/init; do [ -e "$x" ] && { echo ===$x; ls -l "$x"; file "$x" 2>/dev/null || true; }; done
