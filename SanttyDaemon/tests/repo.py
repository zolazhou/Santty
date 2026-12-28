"""All Git commands run in our own local, disposable repository."""
from daemon import Daemon
import subprocess
import uuid


class Repo(Daemon):
    def __init__(self):
        super().__init__()
        self.root = self.home / "work"
        self.root.mkdir()
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Santty Test")
        self.git("config", "user.email", "offline@example.invalid")
        self.index = self.root / ".git/index"
        self.settings = dict(styleMode="conventional_commits", writerCLI="codex",
                             followChangeRequestTemplates=True)

    def git(self, *args, check=True):
        return subprocess.run(["git", *args], env=self.env, cwd=self.root, text=True,
                              capture_output=True, check=check).stdout.strip()

    def write(self, files):
        for name, value in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(value, encoding="utf-8")

    def seed(self, files):
        self.write(files)
        self.git("add", "-A")
        self.git("commit", "-m", "chore: seed docs")

    def script(self, name, body):
        path = self.home / name
        path.write_text("#!/bin/sh\nset -eu\n" + body + "\n")
        path.chmod(0o700)
        return path

    def status(self, lookup=False):
        return self.a.call("git.status", dict(workingDirectory=str(self.root),
                                             includeRemotePRLookup=lookup))

    def request(self, **args):
        req = dict(workingDirectory=str(self.root), actionID=str(uuid.uuid4()),
                   action="commit", featureBranch=False, settings=self.settings)
        req.update(args)
        return req

    def run(self, fails=False, **args):
        req = self.request(**args)
        result = self.a.reply(self.a.send("git.runStackedAction", req))
        self.events = [v["params"] for v in self.a.pending if v.get("method") == "git.progress"
                       and v["params"]["actionID"] == req["actionID"]]
        assert self.events[0]["kind"] == "action_started", result
        assert self.events[-1]["kind"] == ("action_failed" if fails else "action_finished"), result
        assert ("error" in result) == fails, result
        return result["error"]["message"] if fails else result["result"]

    def snapshot(self):
        objects = sorted(path for path in (self.root / ".git/objects").rglob("*") if path.is_file())
        return self.index.read_bytes(), objects
