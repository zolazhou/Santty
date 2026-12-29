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
    if method == "set_thinking_level" or (method == "turn/start" and "effort" in msg["params"]):
        with open(os.path.join(os.environ["HOME"], "effort"), "w") as record:
            record.write(msg["level"] if method == "set_thinking_level" else msg["params"]["effort"])
    if method in ("session/set_model", "session/set_config_option"):
        params = msg["params"]
        with open(os.path.join(os.environ["HOME"], "model"), "w") as record:
            record.write(params["modelId"] if method == "session/set_model"
                         else params["configId"] + "=" + params["value"])
    for data in replies[method]:
        if "result" in data or "data" in data or "error" in data:
            data = dict(data, id=msg["id"])
        print(json.dumps(data), flush=True)
