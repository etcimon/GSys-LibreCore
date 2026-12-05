for t in mc-casack2-l3-t1 mc-casack2-l2hot-t1; do for p in $(pgrep -f "/opt/testharness/runs/$t/"); do echo "kill $p $(ps -o args= -p $p | cut -c1-80)"; kill $p; done; done
sleep 3; pgrep -af "mc-casack2-l3-t[1]|mc-casack2-l2hot-t[1]" | cut -c1-100; echo remote-done
