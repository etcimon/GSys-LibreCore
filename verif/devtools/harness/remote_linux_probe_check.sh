for tag in netboot2 netboot3 netboot4 netboot5; do
  log=/opt/testharness/runs/hyp8-net-$tag-linuxboot/output/run-hyp8.log
  echo ===$tag===
  test -f $log || { echo missing; continue; }
  ls -l $log | awk '{print "size="$5}'
  grep -aiE 'virtio|eth[0-9]|network|panic|oops|BUG:' $log | tail -20 || true
  tail -4 $log | sed 's/\x1b\[[0-9;]*m//g' || true
done
