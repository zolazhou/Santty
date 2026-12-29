import json
import shutil
import signal
from pathlib import Path
from repo import Repo

# A launcher can block SIGCHLD. Close the pipes before exiting so pipe EOF
# cannot also wake Tokio to reap an already-exited Git process.
with Repo() as d:
    d.env["REAL_GIT"] = shutil.which("git", path=d.env["PATH"])
    d.script("git", """
if [ "$1" = rev-parse ] && [ "$2" = --show-toplevel ]; then
    "$REAL_GIT" "$@"
    exec 1>&- 2>&-
    exec sleep 0.15
fi
exec "$REAL_GIT" "$@"
""")
    previous = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGCHLD})
    try:
        d.a = d.start()
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, previous)
    assert d.status()["branch"] == "main"

fixture = json.loads(Path("../../contracts/corpus/replay/git_status_fixture.json").read_text())
with Repo() as d:
    d.a = d.start()
    assert not d.a.call("git.status", dict(workingDirectory=str(d.home),
                                          includeRemotePRLookup=False))["isGitRepository"]
    assert d.status()["isUnbornHead"]
    d.seed(fixture["initialFiles"])
    d.write(fixture["modifiedStagedFiles"])
    d.git("add", "-A")
    d.write(fixture["modifiedUnstagedFiles"])
    d.write(fixture["untrackedFiles"])
    actual = d.status()
    assert Path(actual["repoRoot"]).samefile(d.root)
    actual["repoRoot"] = "<REPO_ROOT>"
    assert actual == fixture["expectedStatus"], actual
    before = d.index.read_bytes()
    for bad in [{"expectedBranch": "wrong"}, {"filePaths": ["../index"]}, {"filePaths": []}]:
        d.run(True, commitMessage="must fail", **bad)
    hook = d.script("work/.git/hooks/pre-commit", "echo hook-failed-line >&2; exit 1")
    assert "hook-failed-line" in d.run(True, commitMessage="fail")
    assert any(v.get("outputLine") == "hook-failed-line" for v in d.events)
    assert before == d.index.read_bytes()
    d.script("work/.git/hooks/pre-commit", "echo hook-running >&2; sleep 120")
    head = d.git("rev-parse", "HEAD")
    req = d.request(commitMessage="cancel")
    n = d.a.send("git.runStackedAction", req)
    d.a.until(lambda v: v.get("method") == "git.progress" and v["params"].get("outputLine") == "hook-running")
    assert "error" in d.a.reply(d.a.send("git.runStackedAction", req))
    assert d.a.call("git.cancelAction", dict(actionID=req["actionID"]))["ok"]
    assert "cancelled" in d.a.reply(n)["error"]["message"]
    d.a.until(lambda v: v.get("method") == "git.progress" and v["params"]["actionID"] == req["actionID"]
              and v["params"]["kind"] == "action_failed")
    assert d.git("rev-parse", "HEAD") == head and d.index.read_bytes() == before
    hook.unlink()
    result = d.run(commitMessage="fix: one\n\nmessage", filePaths=["b.txt"])
    assert result["commit"]["status"] == "created" and not result["commit"]["indexSyncFailed"]
    assert d.git("diff", "--cached", "--name-only") == "a.txt"
    assert d.git("show", "--name-only", "--format=", "HEAD") == "b.txt"
    assert d.git("log", "-1", "--format=%B") == "fix: one\n\nmessage"
    d.run(commitMessage="rest")
    assert d.run(commitMessage="empty")["commit"]["status"] == "skipped_no_changes"
    assert d.run()["summaryTitle"] == "Nothing to commit"
    d.git("mv", "c.txt", "two words.txt")
    (d.root / "binary").write_bytes(b"\x00binary")
    files = {v["path"]: v for v in d.status()["files"]}
    assert files["binary"]["isBinary"]
    assert files["two words.txt"]["previousPath"] == "c.txt"
    d.run(commitMessage="rename")
    d.git("checkout", "--detach")
    assert d.status()["isDetachedHead"]
    assert "detached" in d.run(True, action="commit_push")
    d.git("checkout", "-b", "conflict")
    d.write({"a.txt": "side\n"})
    d.git("commit", "-am", "side")
    d.git("checkout", "main")
    d.write({"a.txt": "main\n"})
    d.git("commit", "-am", "main")
    d.git("merge", "conflict", check=False)
    status = d.status()
    assert status["inProgressOperation"] == "merge" and status["hasMergeConflicts"]
    assert "a.txt" in d.run(True, commitMessage="blocked")

with Repo() as d:
    d.a = d.start()
    d.write({"hello.txt": "hello\n"})
    assert d.status()["files"][0]["addedLines"] == 1
    assert d.run(commitMessage="initial")["commit"]["commitSha"] == d.git("rev-parse", "HEAD")
    assert not d.status()["files"]
