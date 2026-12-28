"""Black-box RPC client. Never inherit the user's socket, API keys, or git config."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import uuid


class Client:
    def __init__(self, home):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(10)
        self.sock.connect(str(home / "run/santtyd.sock"))
        self.reader = self.sock.makefile("rb")
        self.seq = 0
        self.pending = []

    def close(self):
        self.reader.close()
        self.sock.close()

    def send(self, method, params=None):
        self.seq += 1
        msg = dict(jsonrpc="2.0", method=method, id=self.seq)
        if params is not None:
            msg["params"] = params
        self.sock.sendall(json.dumps(msg).encode() + b"\n")
        return self.seq

    def until(self, check):
        for i, msg in enumerate(self.pending):
            if check(msg):
                return self.pending.pop(i)
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            line = self.reader.readline()
            assert line, self.pending
            msg = json.loads(line)
            if check(msg):
                return msg
            self.pending.append(msg)
        raise AssertionError(self.pending)

    def reply(self, n):
        return self.until(lambda msg: msg.get("id") == n)

    def call(self, method, params=None):
        msg = self.reply(self.send(method, params))
        assert "result" in msg, (method, msg)
        return msg["result"]

    def event(self, key):
        return self.until(lambda msg: msg.get("method") == "session.event"
                          and key in msg["params"]["event"])["params"]


class Daemon:
    def __init__(self):
        # Keep macOS socket paths short. Linux runners can isolate the test
        # database and the Git worktrees on their own temporary volume.
        tmp = "/tmp" if sys.platform == "darwin" else tempfile.gettempdir()
        self.tmp = tempfile.TemporaryDirectory(prefix="sd-", dir=tmp)
        self.home = Path(self.tmp.name)
        self.env = dict(HOME=str(self.home), SANTTY_HOME=str(self.home),
                        PATH=f"{self.home}:/usr/bin:/bin", LANG="C", GIT_CONFIG_NOSYSTEM="1",
                        GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="file")
        self.env["TMPDIR"] = tmp
        self.env["PATH"] = str(self.home) + ":/usr/bin:/bin:" + str(Path(sys.executable).parent)
        self.id = dict(threadID=str(uuid.uuid4()).upper())
        self.clients = []

    def start(self, idle=60):
        self.proc = subprocess.Popen([sys.argv[1], "run", "--idle-timeout", str(idle)],
                                     env=self.env, cwd=self.home)
        for _ in range(200):
            assert self.proc.poll() is None
            try:
                return self.client()
            except (ConnectionRefusedError, FileNotFoundError):
                time.sleep(.05)
        raise AssertionError("startup timeout")

    def client(self):
        c = Client(self.home)
        self.clients.append(c)
        return c

    def stop(self):
        for c in self.clients:
            c.close()
        self.clients.clear()
        if hasattr(self, "proc") and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
                raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.stop()
        self.tmp.cleanup()

    def spec(self, kind="acp"):
        return dict(providerID=kind, displayName=kind, protocolKind=kind,
                    executableName=sys.executable, defaultArguments=[str(Path("interactive.py").resolve()), kind],
                    extraArguments=[], extraEnvironment={})

    def ensure(self, kind="acp"):
        return dict(**self.id, launchSpec=self.spec(kind), workingDirectory=str(self.home),
                    permissionMode="ask")

    def turn(self, text, turn=None):
        return dict(**self.id, turnID=turn or text, displayText=text, wireText=text,
                    delivery="standard", attachments=[], imagePaths=[])
