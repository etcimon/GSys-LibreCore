set -e
cd /mnt/e/cva6
python3 .devin-tmp/fix_ai.py
bash -n build-platform/workspace/build/autoingest.sh && echo syntax-ok
timeout 120 python3 verif/regress/remote/testharness_proxy.py shell --allow-overlap "pkill -f 'bash autoingest.sh' ; echo killed" 2>&1 | grep -v th-proxy
timeout 120 python3 .devin-tmp/push_file.py build-platform/workspace/build/autoingest.sh /opt/testharness/tracedb/autoingest.sh 2>&1 | tail -2
timeout 120 python3 verif/regress/remote/testharness_proxy.py shell --allow-overlap "cd /opt/testharness/tracedb && setsid nohup bash autoingest.sh 300 >/dev/null 2>&1 < /dev/null & sleep 20; pgrep -af 'bash autoingest.sh'; tail -4 /opt/testharness/tracedb/autoingest.log" 2>&1 | grep -v th-proxy
