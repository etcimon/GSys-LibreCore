cd /mnt/e/cva6
for t in mc-coverage-t1 mc-coverage-t2 mc-casdiag2-t1 mc-l2hot-bigbudget hyp8-witness-zicclsmfix-bounded1m hyp8-witness-zicclsmfix-cycprog13; do
  timeout 300 python3 verif/regress/remote/testharness_proxy.py pull --tag $t --dest /home/etcim/cva6-remote-runs/$t 2>&1 | grep -vE "transport init|ssh key" | tail -1
done
ls -d /home/etcim/cva6-remote-runs/{mc-coverage-t1,mc-coverage-t2,mc-casdiag2-t1,mc-l2hot-bigbudget,hyp8-witness-zicclsmfix-bounded1m,hyp8-witness-zicclsmfix-cycprog13}
