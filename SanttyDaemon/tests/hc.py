#!/usr/bin/env python3
"""Framed hc stub. Runs only with the isolated daemon test HOME."""
import json
import struct
import sys

source = sys.stdin.buffer
dest = sys.stdout.buffer
assert sys.argv[1:] == ["connect"]
assert json.loads(source.readline())["params"] == {"generation": 1, "framed": True}
hello = dict(generation=1, framed=True, core=dict(id="local", name="Test"), version="test",
             methods=["terminal.run", "terminal.attach", "terminal.get", "terminal.kill", "events.subscribe"])
dest.write(json.dumps(dict(id=0, result=hello)).encode() + b"\n")
dest.flush()


def send(channel, kind, payload):
    dest.write(struct.pack("<IBI", channel, kind, len(payload)) + payload)
    dest.flush()


terminal = dict(address="t1", title="Shell", cwd="/tmp", state="running", cols=80, rows=24)
while header := source.read(9):
    channel, kind, size = struct.unpack("<IBI", header)
    data = source.read(size)
    if channel == 91:
        if kind == 2:
            continue
        assert kind == 1 and data == struct.pack("<I", 5)
        send(91, 0, b"ack")
        continue
    if channel == 92:
        assert kind == 1
        continue
    assert channel == 0
    request = json.loads(data)
    method = request["method"]
    if method == "machine.list":
        result = dict(machines=[])
    elif method == "terminal.list":
        assert request["params"] == dict(all=True, labels={"santty-pane": "66666666-7777-4888-8999-AAAAAAAAAAAA"})
        result = dict(terminals=[terminal])
    elif method == "terminal.attach":
        assert request["params"]["terminal"] == "t1"
        result = dict(channel=91, terminal=terminal)
    elif method == "events.subscribe":
        result = dict(channel=92, seq=1, terminals=[terminal])
    else:
        raise AssertionError(method)
    send(0, 0, json.dumps(dict(id=request["id"], result=result)).encode())
    if method == "terminal.attach":
        send(91, 0, b"hello")
    if method == "events.subscribe":
        send(92, 0, b'{"method":"event","params":{"seq":2,"terminal":"t1","type":"title","data":{"title":"New"}}}\n')
        send(92, 0, b'{"method":"event","params":{"seq":3,"terminal":"t1","type":"lost","data":{"reason":"disconnected"}}}\n')
