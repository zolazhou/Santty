from daemon import Daemon

for kind in ["acp", "piRPC", "codexAppServer"]:
    with Daemon() as d:
        a = d.start()
        b = d.client()
        a.call("session.ensure", d.ensure(kind))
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
        b.call("session.stop", d.id)
