from daemon import Daemon

for kind in ["acp", "piRPC", "codexAppServer"]:
    with Daemon() as d:
        a = d.start()
        b = d.client()
        caps = a.call("session.ensure", d.ensure(kind))["snapshot"]["capabilities"]
        assert caps["supportsPermissionModes"]
        assert caps["supportedPermissionModes"] == ["ask", "autoEdit", "auto", "fullAccess"]
        a.call("session.subscribe", d.id)
        a.call("turn.send", d.turn("ask"))
        ev = a.event("approvalRequested")
        req = ev["event"]["approvalRequested"]["_0"]
        if kind != "piRPC":
            assert req["subtitle"] == "check required"
            assert req["detail"] == ("pnpm test" if kind == "acp" else "swift test")
        a.close()
        snap = b.call("session.subscribe", d.id)["snapshot"]
        assert snap["pendingApprovals"] == [req]
        answer = dict(**d.id, requestID=req["id"],
                      decision={"selected": {"optionID": req["options"][0]["id"]}})
        assert b.call("approval.respond", answer)["status"] == "applied"
        assert b.call("approval.respond", answer)["status"] == "alreadyResolved"
        q = b.event("questionRequested")["event"]["questionRequested"]["_0"]
        value = dict(questionID="name", selectedOptionIDs=[], displayValues=["test"])
        result = b.call("question.respond", dict(**d.id, requestID=q["id"],
                                                 resolution={"answered": {"_0": [value]}}))
        assert result["status"] == "applied"
        if kind == "acp":
            form = b.event("questionRequested")["event"]["questionRequested"]["_0"]
            field, = form["questions"]
            assert not form.get("title") and field["header"] == "Choose a database"
            assert field["id"] == "q1" and field["prompt"] == "Which database?"
            assert field["allowsOther"] and field["placeholder"] == "Specify another database"
            assert [(o["id"], o["label"]) for o in field["options"]] == [("1", "SQLite"), ("2", "PostgreSQL")]
            value = dict(questionID="q1", selectedOptionIDs=[], displayValues=["DuckDB"], customText="DuckDB")
            b.call("question.respond", dict(**d.id, requestID=form["id"], resolution={"answered": {"_0": [value]}}))
        b.event("turnCompleted")
        assert not b.call("session.list")[0]["isBusy"]
        stored = b.call("thread.get", d.id)["turns"][0]
        assert "resolvedApproval" in stored["items"][0]
        assert "resolvedQuestion" in stored["items"][1]
        if kind == "acp":
            b.call("session.setPermissionMode", dict(**d.id, mode="autoEdit"))
            assert (d.home / "mode").read_text() == "accept-edits"
            # A native reviewer has already checked this edit and escalated it.
            b.call("turn.send", d.turn("check:edit"))
            b.event("approvalRequested")
        b.call("session.setPermissionMode", dict(**d.id, mode="fullAccess"))
        if kind == "acp":
            assert (d.home / "mode").read_text() == "default"
            b.event("approvalResolved")
            b.event("turnCompleted")
        b.call("turn.send", d.turn("auto-ask"))
        approval = b.event("approvalAutoApproved")["event"]["approvalAutoApproved"]
        assert approval["decision"] == answer["decision"]
        b.event("questionRequested")  # The peer only asks after receiving Allow.
        snap = b.call("session.subscribe", d.id)["snapshot"]
        assert not snap["pendingApprovals"] and snap["pendingQuestions"]
        assert "running" in snap["turns"][-1]["status"]
        assert snap["turns"][-1]["items"][0]["approval"]["resolution"] == answer["decision"]
        assert not any("approvalRequested" in m["params"]["event"] for m in b.pending
                       if m.get("method") == "session.event")
        b.call("session.stop", d.id)

# No ACP mode support. Santty must review requests and use the peer's own option IDs.
with Daemon() as d:
    (d.home / "no-modes").touch()
    a = d.start()
    params = dict(d.ensure(), permissionMode="fullAccess")
    params["launchSpec"]["providerID"] = "antigravity"
    snap = a.call("session.ensure", params)["snapshot"]
    assert snap["permissionMode"] == "fullAccess"
    a.call("session.subscribe", d.id)
    for mode, action, automatic in [
        ("fullAccess", "execute", True), ("ask", "execute", False),
        ("autoEdit", "edit", True), ("autoEdit", "execute", False),
        ("auto", "read", True), ("auto", "execute", False),
    ]:
        if mode != "fullAccess":
            a.call("session.setPermissionMode", dict(**d.id, mode=mode))
        a.call("turn.send", d.turn("check:" + action, mode + action))
        if automatic:
            event = a.event("approvalAutoApproved")["event"]["approvalAutoApproved"]
            assert event["decision"]["selected"]["optionID"] == "once-42"
        else:
            a.event("approvalRequested")
            a.call("session.setPermissionMode", dict(**d.id, mode="fullAccess"))
            a.event("approvalResolved")
        a.event("turnCompleted")
        assert not a.call("session.list")[0]["hasPendingApproval"]
        assert "resolvedApproval" in a.call("thread.get", d.id)["turns"][-1]["items"][0]

# Antigravity can still request permission for every command in native Auto.
with Daemon() as d:
    a = d.start()
    params = dict(d.ensure(), permissionMode="auto")
    params["launchSpec"]["providerID"] = "antigravity"
    a.call("session.ensure", params)
    assert (d.home / "mode").read_text() == "auto"
    a.call("session.subscribe", d.id)
    for mode, action, automatic in [
        ("auto", "execute:find src -type f -name '*.rs' | grep -E '(one|two)'", True),
        ("auto", 'execute:rg -n "foo|bar" src | head -n 60', True),
        ("auto", "execute:ls -la src 2>/dev/null; find . -maxdepth 2 -type d", True),
        ("auto", "edit", True),
        ("auto", "execute:find src -delete", False),
        ("auto", "execute:ls && rm file", False),
        ("auto", "bypass:pwd", False),
        ("autoEdit", "execute:ls", False),
        ("ask", "execute:ls", False),
    ]:
        if mode != "auto":
            a.call("session.setPermissionMode", dict(**d.id, mode=mode))
        a.call("turn.send", d.turn("check:" + action, mode + action))
        ev = a.until(lambda m: m.get("method") == "session.event" and
                     {"approvalRequested", "approvalAutoApproved"}.intersection(m["params"]["event"]))
        event = ev["params"]["event"]
        assert ("approvalAutoApproved" in event) == automatic, (mode, action)
        if not automatic:
            a.call("approval.respond", dict(**d.id, requestID=event["approvalRequested"]["_0"]["id"],
                                           decision={"selected": {"optionID": "once-42"}}))
        a.event("turnCompleted")
        assert not a.call("session.list")[0]["hasPendingApproval"]
