#!/bin/bash
grep -E "cycprog|retired=" /opt/testharness/runs/mc-pipefix-brfix-t1/output/mc_branchy.log | tail -8
