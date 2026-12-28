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
        b.event("turnCompleted")
        assert not b.call("session.list")[0]["isBusy"]
        stored = b.call("thread.get", d.id)["turns"][0]
        assert "resolvedApproval" in stored["items"][0]
        assert "resolvedQuestion" in stored["items"][1]
        b.call("session.stop", d.id)
