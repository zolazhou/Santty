from daemon import Daemon
import time

with Daemon() as d:
    a = d.start()
    b = d.client()
    assert a.call("sessions.subscribe") == []
    request = dict(d.ensure(), permissionMode="fullAccess")
    one = a.send("session.ensure", request)
    two = b.send("session.ensure", request)
    info = a.reply(one)["result"]
    assert info["snapshot"]["permissionMode"] == "fullAccess"
    assert info["snapshot"]["capabilities"]["supportedPermissionModes"] == ["ask", "autoEdit", "auto", "fullAccess"]
    assert (d.home / "mode").read_text() == "default"
    assert b.reply(two)["result"]["epoch"] == info["epoch"]
    assert (d.home / "starts").read_text() == "acp\n"
    a.until(lambda v: v.get("method") == "sessions.updated")
    a.call("sessions.unsubscribe")
    a.call("session.subscribe", d.id)
    a.call("session.subscribe", d.id)
    b.call("session.subscribe", d.id)
    assert a.call("session.list")[0]["subscriberCount"] == 2
    a.call("turn.send", d.turn("test"))
    first = a.event("turnStarted")
    assert first == b.event("turnStarted")
    end = a.event("turnCompleted")
    assert b.event("turnCompleted") == end
    assert not [v for v in a.pending if v.get("method") == "session.event"
                and "turnStarted" in v["params"]["event"]]
    b.call("session.unsubscribe", d.id)
    cursor = dict(**d.id, epoch=first["epoch"], afterSeq=first["seq"])
    missed = b.call("session.subscribe", cursor)
    assert "snapshot" not in missed
    assert [v["seq"] for v in missed["replayedEvents"]] == list(range(first["seq"]+1, end["seq"]+1))
    assert b.call("session.subscribe", dict(cursor, epoch=99))["snapshot"]["turns"][0]["items"][0]["assistantText"]["text"] == "done"
    a.call("turn.send", d.turn("test"))
    assert a.call("session.list")[0]["latestSeq"] == end["seq"]
    a.call("session.setModel", dict(**d.id, modelID="favourite"))
    a.call("session.setPermissionMode", dict(**d.id, mode="autoEdit"))
    assert (d.home / "mode").read_text() == "accept-edits"
    a.call("session.refreshSubscriptionUsage", d.id)
    assert a.event("subscriptionUsageUpdated")["event"]["subscriptionUsageUpdated"]["_0"]["windows"][0]["usedPercent"] == 12
    a.call("turn.send", d.turn("hold"))
    assert a.call("daemon.hello")["runningTurnCount"] == 1
    assert a.reply(a.send("turn.send", d.turn("busy")))["error"].get("kind") != "closed"
    a.call("turn.cancel", d.id)
    assert a.event("turnCompleted")["event"]["turnCompleted"]["stopReason"] == "cancelled"
    other = a.call("session.switchProvider", dict(**d.id, launchSpec=d.spec("piRPC")))
    assert other["epoch"] > first["epoch"]
    assert "full" in other["snapshot"]["pendingHandoff"]
    assert a.call("session.subscribe", cursor)["snapshot"]["providerID"] == "piRPC"
    a.call("session.switchProvider", dict(**d.id, launchSpec=d.spec()))
    assert (d.home / "resumed").exists()
    a.call("turn.send", d.turn("crash"))
    a.event("disconnected")
    assert "failed" in a.call("thread.get", d.id)["turns"][-1]["status"]
    assert a.call("session.ensure", d.ensure())["epoch"] > other["epoch"]
    a.call("session.stop", d.id)
    assert a.call("session.list") == []
    d.stop()
    a = d.start(idle=1)
    loaded = a.call("session.ensure", d.ensure())
    assert len(loaded["snapshot"]["turns"]) == 3
    a.call("session.subscribe", d.id)
    time.sleep(1.4)
    assert a.call("session.list")
    a.call("session.unsubscribe", d.id)
    for _ in range(40):
        if not a.call("session.list"):
            break
        time.sleep(.1)
    assert not a.call("session.list")
    turn = d.turn("after-idle")
    for method, params in [("session.subscribe", cursor), ("turn.send", turn)]:
        error = a.reply(a.send(method, params))["error"]
        assert error.get("kind") == "closed", error
        assert error["message"] == f"No active session for thread {d.id['threadID']}"
    a.call("session.ensure", d.ensure())
    a.call("session.subscribe", d.id)
    a.call("turn.send", turn)
    a.event("turnCompleted")
    assert [t["id"] for t in a.call("thread.get", d.id)["turns"]].count(turn["turnID"]) == 1
    assert not a.call("daemon.drain")["drainedImmediately"]
    a.call("session.unsubscribe", d.id)
    assert d.proc.wait(timeout=5) == 0

# Kill only this isolated child while a prompt is in flight. On restart the
# previous epoch is stale and the submitted turn must not be sent a second time.
with Daemon() as d:
    a = d.start()
    initial = a.call("session.ensure", d.ensure())
    a.call("session.subscribe", d.id)
    a.call("turn.send", d.turn("hold"))
    begun = a.event("turnStarted")
    d.proc.kill()
    assert d.proc.wait(timeout=5) < 0
    d.stop()
    b = d.start()
    restored = b.call("session.ensure", d.ensure())
    assert restored["epoch"] > initial["epoch"]
    sub = b.call("session.subscribe", dict(**d.id, epoch=begun["epoch"], afterSeq=begun["seq"]))
    assert "failed" in sub["snapshot"]["turns"][0]["status"]
    assert not b.call("session.list")[0]["isBusy"]
    b.call("turn.send", d.turn("hold"))
    assert not b.call("session.list")[0]["isBusy"]
    b.call("turn.send", d.turn("after-restart"))
    b.event("turnCompleted")
    assert [t["id"] for t in b.call("thread.get", d.id)["turns"]] == ["hold", "after-restart"]
