echo U17_BEGIN
python3 -c 'from pathlib import Path; b=Path("/opt/testharness/runs/hyp8-netwitness-netbootw17diag/output/uart.txt").read_bytes(); print(len(b)); print(repr(b))'
echo U17_END
