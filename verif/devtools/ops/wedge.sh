#!/bin/bash
for pair in "mc-pipefix-cov-t1 mc_branchy" "mc-pipefix-coh-t1 mc_smode_parallel"; do
  set -- $pair; tag=$1; tst=$2
  echo "########## $tag / $tst ##########"
  L=/opt/testharness/runs/$tag/output/$tst.log
  echo "--- file size:"; wc -l $L
  echo "--- last 40 lines:"; tail -40 $L
  echo "--- hang/stall census markers:"; grep -nE "hang|stall-census|retire|FE:| wedg|WEDG|budget" $L | tail -25
done
