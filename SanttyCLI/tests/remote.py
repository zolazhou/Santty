"""Run after cargo build --workspace. All sockets, pairing and profiles are ephemeral."""
from concurrent.futures import ThreadPoolExecutor
import select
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


def forwarding(app):
    status = rpc(app, "mobile.status")
    device = status["devices"][0]["id"]
    grant = ("server", "mobile", "ports", device)
    assert cli(*grant)["ports"] == []
    with socket.create_server(("127.0.0.1", 0)) as server:
        server.settimeout(8)
        remote = server.getsockname()[1]
        args = ("--target", "paired", "forward", str(remote))
        assert cli(*args, status=1)["errorCode"] == "forward_failed"
        def denied(core, *extra):
            with subprocess.Popen([BIN / "santty", *args, "--workspace-core", core, "--json", *extra],
                                  env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                child.wait(timeout=10)
                return json.loads(child.stdout.read())
        assert "does not match" in denied("wrong")["error"]
        host = "--workspace-host=" + status["relayHostID"]
        approve = "--allow-device=" + device
        pending = dict(status="needsGrant", deviceID=device, hostPubKey=status["hostPubKey"], selfService=False)
        assert denied("local") == denied("local", host, approve) == pending
        assert cli(*grant)["ports"] == []
        assert cli(*grant, "3000")["ports"] == [3000]
        assert cli(*grant, "--self-service", "on")["selfService"]
        assert denied("local", host) == dict(pending, selfService=True)
        assert "does not match" in denied("wrong", host, approve)["error"]
        assert "does not match" in denied("local", "--workspace-host=wrong", approve)["error"]
        assert "changed" in denied("local", host, "--allow-device=wrong")["error"]
        assert cli(*grant)["ports"] == [3000]
        assert cli("--target", "paired", "forward", f"{remote}:{remote}", status=1)["errorCode"] == "forward_failed"
        managed = [BIN / "santty", "--target=paired", "forward", str(remote), "--json"]
        wrong = subprocess.Popen([*managed, "--workspace-core=different"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        assert wrong.wait(timeout=10) == 1
        assert "does not match" in json.loads(wrong.stdout.readline())["error"]
        managed_proc = subprocess.Popen([*managed, "--workspace-core=local", host, approve], env=env, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, bufsize=0)
        try:
            assert select.select([managed_proc.stdout], [], [], 10)[0]
            mapping = json.loads(managed_proc.stdout.readline())
            assert mapping["status"] == "forwarding"
            assert cli(*grant)["ports"] == [3000, remote]
            rpc(app, "mobile.configure", enabled=True)
            for expected in [{"status": "reconnecting"}, mapping]:
                assert select.select([managed_proc.stdout], [], [], 10)[0]
                assert json.loads(managed_proc.stdout.readline()) == expected
            # Revocation must not replay the original approval on reconnect.
            assert cli(*grant, "--clear")["selfService"] is False
            assert json.loads(managed_proc.stdout.readline()) == {"status": "reconnecting"}
            assert json.loads(managed_proc.stdout.readline()) == pending
            assert managed_proc.wait(timeout=5) == 0
            assert cli(*grant, str(remote))["ports"] == [remote]
        finally:
            if managed_proc.poll() is None:
                managed_proc.kill()
                managed_proc.wait()
        proc = subprocess.Popen([BIN / "santty", *args, "--json"], env=env, stdout=subprocess.PIPE)

        def ready():
            assert select.select([proc.stdout], [], [], 10)[0], "forward timed out"
            mapping = json.loads(proc.stdout.readline())
            assert mapping["remotePort"] == remote and mapping["localPort"] != remote
            return ("127.0.0.1", mapping["localPort"])

        def transfer(data):
            with socket.create_connection(local, timeout=15) as client:
                client.sendall(data)
                client.shutdown(socket.SHUT_WR)
                assert client.makefile("rb").read() == data[::-1]

        def respond():
            with server.accept()[0] as peer:
                peer.settimeout(15)
                data = peer.makefile("rb").read()
                peer.sendall(data[::-1])

        try:
            local = ready()
            with socket.create_connection(local, timeout=8) as ws, server.accept()[0] as peer:
                peer.settimeout(8)
                ws.sendall(b"before")
                assert peer.recv(6, socket.MSG_WAITALL) == b"before"
                with ThreadPoolExecutor(24) as pool:
                    calls = [pool.submit(transfer, os.urandom(n)) for n in [1024, 513, 37] + [360000] * 9]
                    replies = [pool.submit(respond) for _ in calls]
                    for future in calls + replies:
                        future.result(timeout=20)
                peer.sendall(b"after")
                assert ws.recv(5, socket.MSG_WAITALL) == b"after"
                # Replace the host tunnel while a connection is live.
                rpc(app, "mobile.configure", enabled=True)
                assert not ws.recv(1)
            assert ready() == local
            with socket.create_connection(local, timeout=8) as ws, server.accept()[0]:
                assert cli(*grant, "--clear")["ports"] == []
                assert not ws.recv(1)
            assert proc.wait(timeout=8) == 1
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)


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
        # The workspace pairs via stdin, without exposing the payload to a terminal or argv.
        workspace = cli("server", "mobile", "pair")
        paired = subprocess.run([BIN / "santty", "target", "add", "--relay", "--", "workspace"],
                                input=json.dumps(workspace), text=True, env=env, capture_output=True, timeout=12)
        assert paired.returncode == 0 and workspace["payload"]["pairingCode"] not in paired.stdout + paired.stderr
        cli("target", "remove", "workspace")
        assert cli("--target", "paired", "list", status=1)["errorCode"] == "target_unavailable"
        rpc(app, "app.register", appID=APP, instanceID=INSTANCE, relay=True)
        invoke(app, "paired", True)
        forwarding(app)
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
    hc = Path(home) / "hc"
    hc.write_bytes((Path(__file__).resolve().parents[2] / "SanttyDaemon/tests/hc.py").read_bytes())
    hc.chmod(0o700)
    env["PATH"] = home + ":" + env["PATH"]
    daemon = subprocess.Popen([BIN / "santtyd", "run"], env=env)
    try:
        for _ in range(100):
            if Path(env["SANTTY_DAEMON_SOCKET"]).exists():
                break
            time.sleep(.05)
        ssh_bridge()
        test()
        print("CLI SSH bridge, reverse control, Relay and TCP forwarding passed")
    finally:
        for process in [daemon, relay]:
            process.terminate()
            process.wait(timeout=5)
