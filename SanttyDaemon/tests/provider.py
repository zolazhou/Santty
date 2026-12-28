#!/usr/bin/env python3
import json
import os
import sys

with open(os.path.join(os.environ["HOME"], "responses.json")) as source:
    replies = json.load(source)
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method", msg.get("type"))
    if method == "initialized":
        continue
    for data in replies[method]:
        if "result" in data or "data" in data:
            data = dict(data, id=msg["id"])
        print(json.dumps(data), flush=True)
