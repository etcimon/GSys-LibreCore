import json
p = "/opt/testharness/runs/hyp8-ptwtrace-aggregate-t1/output/results.json"
d = json.load(open(p))
new = "ecd9fa8aee5c0a20ef86f099f4efabca392448eb606cd1e29f5d64b7be623a77"
old = d["build"]["modelSha256"]
d["build"]["modelSha256"] = new
json.dump(d, open(p, "w"), indent=2)
print("modelSha256", old, "->", new)
