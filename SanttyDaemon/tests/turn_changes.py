from repo import Repo

with Repo() as d:
    d.seed({"old": "renamed\n", "changed": "base\n", "other": "x\n"})
    d.write({"other": "staged\n"})
    d.git("add", "other")
    d.write({"changed": "before turn\n"})
    before = d.snapshot()
    a = d.start()
    a.call("session.ensure", dict(d.ensure(), workingDirectory=str(d.root)))
    a.call("session.subscribe", d.id)
    a.call("turn.send", d.turn("edit"))
    summary = a.event("turnChangesSummaryUpdated")["event"]["turnChangesSummaryUpdated"]["summary"]
    assert d.snapshot() == before
    assert summary["totalAddedLines"] == 2 and summary["totalRemovedLines"] == 0, summary
    files = {v["path"]: v for v in summary["files"]}
    assert set(files) == {"changed", "new", "untracked"}
    assert files["new"]["previousPath"] == "old"
    assert "+added by turn" in files["changed"]["unifiedPatch"]
    assert a.call("thread.get", d.id)["turns"][-1]["changesSummary"] == summary
