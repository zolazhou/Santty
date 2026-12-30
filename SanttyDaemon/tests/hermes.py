"""Exercise the built-in Hermes command through an isolated daemon and Unix socket."""
from pathlib import Path
import shutil

from daemon import Daemon


def approve(client, request, option):
    answer = dict(**d.id, requestID=request["id"], decision={"selected": {"optionID": option}})
    assert client.call("approval.respond", answer)["status"] == "applied"


with Daemon() as d:
    exe = d.home / "hermes-acp"
    shutil.copyfile(Path("hermes_peer.py"), exe)
    exe.chmod(0o700)
    a = d.start()
    provider, = (p for p in a.call("providers.list") if p["providerID"] == "hermes")
    assert provider["installed"] and provider["resolvedExecutablePath"] == str(exe)
    assert provider["displayName"] == "Hermes Agent" and provider["protocolKind"] == "acp"
    assert provider["executableName"] == "hermes-acp" and provider["defaultArguments"] == []
    models = a.call("models.probe", dict(providerID="hermes"))["modelsByProvider"]["hermes"]
    assert [m["id"] for m in models] == ["provider:base", "provider:guarded"]
    (d.home / "closed").unlink()
    params = d.ensure()
    params["launchSpec"].update({k: provider[k] for k in (
        "providerID", "displayName", "protocolKind", "executableName", "defaultArguments")})
    params["permissionMode"] = "fullAccess"
    snap = a.call("session.ensure", params)["snapshot"]
    caps = snap["capabilities"]
    assert caps["supportsImageInput"] and caps["supportsResume"] and caps["supportsModelSelection"]
    assert caps["supportedPermissionModes"] == ["ask", "autoEdit", "auto", "fullAccess"]
    assert snap["permissionMode"] == "fullAccess" and (d.home / "mode").read_text() == "default"
    assert snap["selectedModelID"] == "provider:base"
    a.call("session.subscribe", d.id)
    a.call("session.setPermissionMode", dict(**d.id, mode="autoEdit"))
    assert (d.home / "mode").read_text() == "accept_edits"
    a.call("turn.send", d.turn("work"))
    req = a.event("approvalRequested")["event"]["approvalRequested"]["_0"]
    assert req["detail"] == "pwd" and req["subtitle"] == "Show directory"
    approve(a, req, "allow_once")
    form = a.event("questionRequested")["event"]["questionRequested"]["_0"]
    field, = form["questions"]
    assert field["inputKind"] == "multiSelect"
    value = dict(questionID="answer", selectedOptionIDs=["b", "a"], displayValues=["B", "A"])
    a.call("question.respond", dict(**d.id, requestID=form["id"], resolution={"answered": {"_0": [value]}}))
    assert a.event("toolCallUpdated")["event"]["toolCallUpdated"]["diffs"][0]["newText"] == "new"
    assert a.event("turnCompleted")["event"]["turnCompleted"]["usage"]["inputTokens"] == 12
    completed = a.call("thread.get", d.id)["turns"]
    for choice in ("deny", "allow_once"):
        a.call("session.setModel", dict(**d.id, modelID="provider:guarded"))
        req = a.event("approvalRequested")["event"]["approvalRequested"]["_0"]
        assert req["detail"] == "Confirm switch"
        assert "error" in a.reply(a.send("turn.send", d.turn("premature")))
        assert a.call("session.subscribe", d.id)["snapshot"]["selectedModelID"] == "provider:base"
        approve(a, req, choice)
        if choice == "deny":
            a.event("notice")
        else:
            assert a.event("modelChanged")["event"]["modelChanged"]["modelID"] == "provider:guarded"
        assert a.call("thread.get", d.id)["turns"] == completed
        assert not a.call("session.list")[0]["isBusy"]
    a.call("turn.send", d.turn("hold"))
    a.call("turn.cancel", d.id)
    assert a.event("turnCompleted")["event"]["turnCompleted"]["stopReason"] == "cancelled"
    a.call("session.stop", d.id)
    assert (d.home / "closed").exists()
    d.stop()
    a = d.start()
    params["permissionMode"] = "ask"
    (d.home / "offline").touch()
    assert "error" in a.reply(a.send("session.ensure", params))
    (d.home / "offline").unlink()
    snap = a.call("session.ensure", params)["snapshot"]
    assert snap["sessionID"] == "hermes-session" and len(snap["turns"]) == 2
    sub = a.call("session.subscribe", d.id)["snapshot"]
    commands = sub["availableCommands"] or a.event("commandsUpdated")["event"]["commandsUpdated"]["_0"]
    assert commands[0]["name"] == "status"
    # The saved guarded model is requested after resume. Its confirmation must
    # be observable even when the client subscribes after session.ensure.
    approvals = sub["pendingApprovals"]
    req = approvals[0] if approvals else a.event("approvalRequested")["event"]["approvalRequested"]["_0"]
    approve(a, req, "allow_once")
    a.event("modelChanged")
    assert (d.home / "created").read_text() == "new\nnew\n"  # probe + initial launch only
    a.call("session.stop", d.id)
