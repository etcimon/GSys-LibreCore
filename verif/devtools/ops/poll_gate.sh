cd /mnt/e/cva6
for i in $(seq 1 ${1:-10}); do
  out=""
  for f in build-platform/workspace/build/fixval-status/*.json; do
    s=$(python3 -c "import json,sys;r=json.load(open('$f'));print(r['state'])" 2>/dev/null)
    out="$out $(basename $f .json)=$s"
  done
  echo "$(date -u +%H:%M:%S)$out"
  echo "$out" | grep -qvE "=(waiting_model|running)( |$)" && break
  echo "$out" | grep -qE "=(passed|failed|lost|transport_error)" && break
  sleep 55
done
