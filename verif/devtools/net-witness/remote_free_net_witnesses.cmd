set -u
for pid in 2416409 2632235 2679313 2699795 2740727; do
  if kill -0 $pid 2>/dev/null; then
    cmd=$(ps -p $pid -o cmd= 2>/dev/null)
    case "$cmd" in
      *hyp8-net-netboot*-pgo-build*build-linux-scalar*fw_payload.elf*)
        kill $pid && echo stopped_redundant_net_witness_$pid
        ;;
      *) echo skip_unexpected_pid_$pid ;;
    esac
  fi
done
sleep 1
echo '--- remaining network simulations ---'
ps -eo pid,pcpu,etime,cmd | grep -E 'hyp8-net-netboot[0-9]+.*Variane|hyp8-net-netboot[0-9]+.*fw_payload' | grep -v grep | head -20
echo '--- load ---'
uptime
