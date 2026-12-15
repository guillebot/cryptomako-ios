#!/usr/bin/env python3
"""Per-module line coverage from a SwiftPM codecov JSON (llvm-cov export)."""
import collections, json, sys

data = json.load(open(sys.argv[1]))
per = collections.defaultdict(lambda: [0, 0])
files = []
for f in data["data"][0]["files"]:
    name = f["filename"]
    if "/Sources/" not in name or "/.build/" in name:
        continue
    rel = name.split("/Sources/")[1]
    module = rel.split("/")[0]
    s = f["summary"]["lines"]
    per[module][0] += s["covered"]
    per[module][1] += s["count"]
    files.append((s["percent"], rel, s["count"]))
tc = tt = 0
print(f"{'module':<22}{'lines':>8}{'covered':>9}{'%':>8}")
for m in sorted(per):
    c, t = per[m]
    tc += c
    tt += t
    print(f"{m:<22}{t:>8}{c:>9}{(100.0 * c / t if t else 0):>7.1f}%")
print(f"{'TOTAL':<22}{tt:>8}{tc:>9}{(100.0 * tc / tt if tt else 0):>7.1f}%")
if "--files" in sys.argv:
    print()
    for p, rel, n in sorted(files):
        print(f"{p:6.1f}%  {n:5}  {rel}")
