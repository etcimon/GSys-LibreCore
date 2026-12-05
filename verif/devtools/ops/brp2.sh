#!/bin/bash
grep -oE "cyc=[0-9]+|t=[0-9a-f]+" /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log | tail -5
grep -cE "hang" /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log
