"""Run after cargo build --workspace. All sockets, pairing and profiles are ephemeral."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid

BIN = Path(os.environ.get("CARGO_TARGET_DIR", "target")).resolve() / "debug"
APP, INSTANCE, THREAD, PANE = [str(uuid.uuid4()).upper() for _ in range(4)]


def cli(*args, status=0, stdin=None):
    proc = subprocess.run([BIN / "santty", *args, "--json"], env=env, text=True,
                          input=stdin, capture_output=True, timeout=12)
    assert proc.returncode == status, (args, proc.stderr, proc.stdout)
    return json.loads(proc.stdout)


def connect():
    peer = socket.socket(socket.AF_UNIX)
    peer.settimeout(8)
    peer.connect(env["SANTTY_DAEMON_SOCKET"])
    return peer.makefile("rwb", buffering=0)


def rpc(peer, method, **params):
    peer.write(json.dumps(dict(jsonrpc="2.0", id=1, method=method, params=params)).encode() + b"\n")
    reply = json.loads(peer.readline())
    assert reply["id"] == 1, reply
    return reply["result"]


def invoke(peer, target, via_relay):
    proc = subprocess.Popen([BIN / "santty", "--target", target, "pane", "split", "self",
                             "--direction", "right", "--json"], env=env, stdout=subprocess.PIPE)
    for command in ["list", "capabilities", "pane.split"]:
        call = json.loads(peer.readline())
        assert call["method"] == "app.request"
        params = call["params"]
        assert params["relay"] is via_relay
        req = params["request"]
        assert req["command"] == command, req
        if command == "list":
            result = dict(tabs=[dict(panes=[dict(id=PANE, threadID=THREAD)])])
        elif command == "capabilities":
            result = dict(capabilities=dict(instanceID=INSTANCE, commands=["pane.split"], serverTime=1234))
        else:
            assert req["paneID"] == PANE and req["direction"] == "right"
            assert req["requestID"].startswith(INSTANCE + ":1234:")
            result = dict(status="created")
        rpc(peer, "app.respond", id=params["id"], response=dict(version=2, **result))
    out, _ = proc.communicate(timeout=10)
    assert proc.returncode == 0 and json.loads(out)["status"] == "created", out


def ssh_bridge():
    # Run the exact remote command locally, with an isolated GUI socket.
    shim = Path(home) / "ssh"
    helper = Path(home) / ".local/bin/santty"
    helper.parent.mkdir(parents=True)
    helper.symlink_to(BIN / "santty")
    shim.write_text("""#!/bin/sh
set -eu
test "$#" = 6
test "$5" = 'test@studio'
test "$6" = 'exec "$HOME/.local/bin/santty" _bridge'
exec "$HOME/.local/bin/santty" _bridge
""")
    shim.chmod(0o700)
    path = home + "/gui.sock"
    text = "test '$HOME' 中文\nsecond line"
    with socket.socket(socket.AF_UNIX) as server:
        server.settimeout(5)
        server.bind(path)
        server.listen(1)
        cli("target", "add", "studio", "--ssh", "test@studio")
        proc = subprocess.Popen([BIN / "santty", "--target", "studio", "pane", "send-text", PANE,
                                 "--text", text, "--json"], stdout=subprocess.PIPE,
                                env=dict(env, PATH=home + ":/usr/bin:/bin", SANTTY_CONTROL_SOCKET=path))
        for expected in ["list", "capabilities", "list", "pane.send-text"]:
            with server.accept()[0] as peer:
                req = json.loads(peer.makefile("rb").readline())
                assert req["command"] == expected
                result = dict(version=2)
                if expected == "capabilities":
                    result["capabilities"] = dict(instanceID=INSTANCE, commands=["pane.send-text"])
                elif expected == "pane.send-text":
                    assert req["text"] == text
                    result["status"] = "accepted"
                peer.sendall((json.dumps(result) + "\n").encode())
        result = json.loads(proc.communicate(timeout=5)[0])
        assert result["status"] == "accepted", result
        cli("target", "remove", "studio")


def test():
    with connect() as app:
        rpc(app, "app.register", appID=APP, instanceID=INSTANCE, relay=False)
        assert cli("target", "list")["apps"][0]["appID"] == APP
        invoke(app, "app:" + APP, False)
        with connect() as other:
            rpc(other, "app.register", appID=str(uuid.uuid4()), instanceID=str(uuid.uuid4()))
            assert cli("--target", "daemon", "list", status=1)["errorCode"] == "ambiguous_target"
            invoke(app, "app:" + INSTANCE, False)
        rpc(app, "mobile.configure", enabled=True, bindHost="127.0.0.1", port=0, relayEnabled=True,
            relayURL="http://" + addr, relayHostToken="test-host", relayClientToken="test-client")
        for _ in range(100):
            if rpc(app, "mobile.status")["relay"]["state"] == "connected":
                break
            time.sleep(.05)
        pairing = cli("server", "mobile", "pair")
        cli("target", "add", "paired", "--relay", "--app", APP, stdin=json.dumps(pairing))
        assert cli("--target", "paired", "list", status=1)["errorCode"] == "target_unavailable"
        rpc(app, "app.register", appID=APP, instanceID=INSTANCE, relay=True)
        invoke(app, "paired", True)
        cli("target", "remove", "paired")
        proc = subprocess.Popen([BIN / "santty", "--target", "app:" + APP, "list", "--json"],
                                env=env, stdout=subprocess.PIPE)
        assert json.loads(app.readline())["method"] == "app.request"
    assert json.loads(proc.communicate(timeout=5)[0])["errorCode"] == "result_unknown"
    assert cli("--target", "app:" + APP, "list", status=1)["errorCode"] == "target_unavailable"


with tempfile.TemporaryDirectory(dir="/tmp") as home:
    env = dict(HOME=home, SANTTY_HOME=home, SANTTY_THREAD_ID=THREAD,
               PATH="/usr/bin:/bin", SANTTY_DAEMON_SOCKET=home + "/run/santtyd.sock")
    with socket.socket() as port:
        port.bind(("127.0.0.1", 0))
        addr = "127.0.0.1:" + str(port.getsockname()[1])
    relay = subprocess.Popen([BIN / "santty-relay", "--listen", addr, "--host-tokens", "test-host",
                              "--require-client-token", "--client-tokens", "test-client"], env=env)
    daemon = subprocess.Popen([BIN / "santtyd", "run"], env=env)
    try:
        for _ in range(100):
            if Path(env["SANTTY_DAEMON_SOCKET"]).exists():
                break
            time.sleep(.05)
        ssh_bridge()
        test()
        print("CLI SSH bridge, reverse control and Relay passed")
    finally:
        for process in [daemon, relay]:
            process.terminate()
            process.wait(timeout=5)
