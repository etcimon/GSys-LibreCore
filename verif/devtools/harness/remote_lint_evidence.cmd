for tag in hyp8-net-netboot19-scrpcs-pgo-build hyp8-net-netboot18-pcs-pgo-build; do
 echo ---$tag---
 for f in lint-scalar.log lint-smt2.log; do
   p=/opt/testharness/runs/$tag/output/$f
   printf '%s errors=' "$f"; grep -c '%Error' "$p" 2>/dev/null || echo missing
   printf '%s rc/summary=' "$f"; grep -aE 'LINT OK|lint.*rc|%Error' "$p" 2>/dev/null | tail -2
 done
 echo params; grep -aoE -- '-GNet[A-Za-z0-9_]*=[^ ]+' /opt/testharness/runs/$tag/output/command-build.json /opt/testharness/runs/$tag/output/command-lint-scalar.json 2>/dev/null | sort -u | tr '\n' ' '; echo
done
