#!/usr/bin/env python3
"""Install sample data into the app's data folder, with timestamps shifted to now.

The file is marked "demo": true. The collector drops demo data on its next run,
so sample topics never mix with real ones. Real data is never overwritten."""
import datetime as dt
import json
import os
import re
import sys

data_dir = os.environ.get("SRE_RADAR_DATA", os.path.expanduser("~/Library/Application Support/SRERadar"))
target = os.path.join(data_dir, "topics.json")
try:
    with open(target, encoding="utf-8") as f:
        existing = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    existing = None
if isinstance(existing, dict) and existing.get("topics") and not existing.get("demo"):
    sys.exit("topics.json holds real data, not touching it.")

src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "examples", "topics.sample.json")
with open(src, encoding="utf-8") as f:
    raw = f.read()
FMT = "%Y-%m-%dT%H:%M:%SZ"
stamps = set(re.findall(r'"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)"', raw))
parse = lambda s: dt.datetime.strptime(s, FMT).replace(tzinfo=dt.timezone.utc)  # noqa: E731
shift = dt.datetime.now(dt.timezone.utc) - max(parse(s) for s in stamps)
for s in stamps:
    raw = raw.replace('"%s"' % s, '"%s"' % (parse(s) + shift).strftime(FMT))
data = json.loads(raw)
data["demo"] = True
os.makedirs(data_dir, exist_ok=True)
with open(target + ".tmp", "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
os.replace(target + ".tmp", target)
print("Demo data written to", target)
