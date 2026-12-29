from daemon import Daemon
import json
from pathlib import Path

with Daemon() as d:
    agy = d.home / "agy"
    agy.write_bytes(Path("provider.py").read_bytes())
    agy.chmod(0o700)
    neon = "gemini-4-neon"
    models = [{"modelId": f"{neon}-{level.lower()}", "name": f"Gemini Neon ({level})"}
              for level in ("High", "XHigh", "Medium", "Low")]
    models.append({"modelId": "orchestrator", "name": "Orchestrator (Neon)"})
    session = dict(sessionId="sid", models=dict(currentModelId=neon + "-high", availableModels=models))
    (d.home / "responses.json").write_text(json.dumps({
        "initialize": [{"result": {}}], "session/new": [{"result": session}],
        "session/load": [{"result": session}], "session/set_model": [{"result": {}}]
    }))
    legacy = [dict(id=m["modelId"], displayName=m["name"], reasoningOptions=[]) for m in models]
    favorites = [dict(providerID="antigravity", modelID=m["id"]) for m in legacy[:2]]
    threads = d.home / "threads"
    threads.mkdir()
    (threads / "model-catalog.json").write_text(json.dumps(dict(
        version=1, modelsByProvider={"antigravity": legacy}, favorites=favorites)))
    a = d.start()
    hermes, = [p for p in a.call("providers.list") if p["providerID"] == "hermes"]
    assert hermes["protocolKind"] == "acp" and hermes["executableName"] == "hermes-acp"
    cached = a.call("models.catalog")
    assert cached["favorites"] == [dict(providerID="antigravity", modelID=neon)]
    catalog = a.call("models.probe", dict(providerID="antigravity"))["modelsByProvider"]["antigravity"]
    assert cached["modelsByProvider"]["antigravity"] == catalog
    assert not a.call("models.setFavorite", dict(**favorites[0], isFavorite=False))["favorites"]
    family, plain = catalog
    assert family["id"] == neon and family["displayName"] == "Gemini Neon"
    assert family["defaultReasoningID"] == "medium"
    assert [r["id"] for r in family["reasoningOptions"]] == ["low", "medium", "high", "xhigh"]
    assert plain["displayName"] == "Orchestrator (Neon)" and not plain["reasoningOptions"]
    request = d.ensure()
    request["launchSpec"].update(providerID="antigravity", executableName=str(agy), defaultArguments=[])
    snap = a.call("session.ensure", request)["snapshot"]
    assert snap["availableModels"] == catalog
    assert snap["selectedModelID"] == neon and snap["selectedReasoningEffort"] == "high"
    assert not (d.home / "model").exists()
    a.call("session.subscribe", d.id)
    a.call("session.setModel", dict(**d.id, modelID=neon, reasoningEffort="xhigh"))
    assert (d.home / "model").read_text() == neon + "-xhigh"
    assert a.event("modelChanged")["event"]["modelChanged"] == dict(modelID=neon, reasoningEffort="xhigh")
    a.call("session.stop", d.id)
    snap = a.call("session.ensure", dict(request, modelID=neon + "-low"))["snapshot"]
    assert snap["selectedModelID"] == neon and snap["selectedReasoningEffort"] == "low"
    assert (d.home / "model").read_text() == neon + "-low"
    a.call("session.stop", d.id)

    # A saved variant can carry an explicit, newer effort.
    snap = a.call("session.ensure", dict(request, modelID=neon + "-high", reasoningEffort="low"))["snapshot"]
    assert snap["selectedModelID"] == neon and snap["selectedReasoningEffort"] == "low"
    a.call("session.stop", d.id)

    # An unavailable preference must not prevent opening the session.
    (d.home / "model").unlink()
    snap = a.call("session.ensure", dict(request, modelID="retired"))["snapshot"]
    assert snap["selectedModelID"] == neon and snap["selectedReasoningEffort"] == "high"
    assert not (d.home / "model").exists()
    a.call("session.stop", d.id)

    # A rejected restore keeps the server's actual selection. Explicit changes still report errors.
    alternate = dict(session_id="sid", models=dict(current_model_id="test-high", available_models=[
        dict(model_id="test-high", name="Test (High)"), dict(model_id="test-low", name="Test (Low)")]))
    (d.home / "responses.json").write_text(json.dumps({
        "initialize": [{"result": {}}], "session/new": [{"result": alternate}],
        "session/load": [{"result": alternate}], "session/set_model": [{"error": {"code": -32602}}]
    }))
    snap = a.call("session.ensure", dict(request, modelID="test", reasoningEffort="low"))["snapshot"]
    assert (d.home / "model").read_text() == "test-low"
    assert snap["selectedModelID"] == "test" and snap["selectedReasoningEffort"] == "high"
    assert "error" in a.reply(a.send("session.setModel", dict(**d.id, modelID="test", reasoningEffort="low")))
    assert a.call("session.subscribe", d.id)["snapshot"]["selectedReasoningEffort"] == "high"
    a.call("session.stop", d.id)

    # ACP also exposes the model selector as a config option.
    config = dict(id="engine", category="model", currentValue="carbon_high", options=[
        dict(value="carbon_high", name="Carbon High"), dict(value="carbon_low", name="Carbon Low")])
    session = dict(sessionId="sid", configOptions=[config])
    (d.home / "responses.json").write_text(json.dumps({
        "initialize": [{"result": {}}], "session/new": [{"result": session}],
        "session/load": [{"result": session}], "session/set_config_option": [{"result": {}}]
    }))
    snap = a.call("session.ensure", dict(request, modelID="carbon", reasoningEffort="low"))["snapshot"]
    assert snap["selectedModelID"] == "carbon" and snap["selectedReasoningEffort"] == "low"
    assert (d.home / "model").read_text() == "engine=carbon_low"


def launch(d, kind, provider, replies, **selection):
    (d.home / "responses.json").write_text(json.dumps(replies))
    request = d.ensure(kind)
    request["launchSpec"].update(providerID=provider, defaultArguments=[str(Path("provider.py").resolve())])
    client = d.start()
    snap = client.call("session.ensure", dict(request, **selection))["snapshot"]
    client.call("session.subscribe", d.id)
    return client, snap


with Daemon() as d:
    options = dict(id="model", currentValue="one", options=[dict(value="one"), dict(value="two")])
    levels = dict(id="effort", category="thought_level", currentValue="default",
                  options=[dict(value="default"), dict(value="high")])
    a, snap = launch(d, "acp", "opencode", {
        "initialize": [{"result": {}}],
        "session/new": [{"result": dict(sessionId="sid", configOptions=[options])}],
        "session/set_config_option": [{"result": dict(configOptions=[dict(options, currentValue="two"), levels])}]
    })
    assert not snap["availableModels"][0]["reasoningOptions"]
    a.call("session.setModel", dict(**d.id, modelID="two"))
    change = a.event("modelChanged")["event"]["modelChanged"]
    assert [o["id"] for o in change["model"]["reasoningOptions"]] == ["default", "high"]
    assert change["reasoningEffort"] == "default"
    a.call("session.setModel", dict(**d.id, modelID="two", reasoningEffort="high"))
    assert (d.home / "model").read_text() == "effort=high"
    assert a.event("modelChanged")["event"]["modelChanged"]["reasoningEffort"] == "default"

with Daemon() as d:
    active = dict(provider="test", id="one", reasoning=True,
                  thinkingLevelMap=dict(off=None, minimal=None, high=None, max="max"))
    a, snap = launch(d, "piRPC", "pi", {
        "get_available_models": [{"data": dict(models=[active, dict(provider="test", id="two", reasoning=False)])}],
        "get_state": [{"data": dict(model=active, sessionId="sid", thinkingLevel="low")}],
        "set_thinking_level": [{"data": {}}]
    }, modelID="test/one", reasoningEffort="max")
    one, two = snap["availableModels"]
    assert [o["id"] for o in one["reasoningOptions"]] == ["low", "medium", "max"]
    assert not two["reasoningOptions"] and "defaultReasoningID" not in two
    assert (d.home / "effort").read_text() == snap["selectedReasoningEffort"] == "max"

with Daemon() as d:
    models = [dict(provider="test", id=m, reasoning=True) for m in ("one", "two")]
    a, snap = launch(d, "piRPC", "pi", {
        "get_available_models": [{"data": dict(models=models)}],
        "get_state": [{"data": dict(model=models[0], sessionId="sid", thinkingLevel="low")}],
        "set_model": [{"data": models[1]}],
        "set_thinking_level": [{"error": "unsupported level"}]
    })
    assert snap["selectedReasoningEffort"] == "low"
    a.call("session.setModel", dict(**d.id, modelID="test/two", reasoningEffort="high"))
    assert a.event("modelChanged")["event"]["modelChanged"] == dict(modelID="test/two", reasoningEffort="low")

with Daemon() as d:
    a, snap = launch(d, "codexAppServer", "codex", {
        "initialize": [{"result": {}}],
        "model/list": [{"result": dict(models=[
            dict(id="hidden", hidden=True), dict(model="visible", isDefault=True,
                supportedReasoningEfforts=["low", dict(reasoningEffort="high")], defaultReasoningEffort="high")])}],
        "thread/start": [{"result": dict(thread=dict(id="thread"))}],
        "turn/start": [{"result": dict(turn=dict(id="turn"))},
                       dict(method="turn/completed", params=dict(threadId="thread", turn=dict(id="turn", status="completed")))]
    }, modelID="removed", reasoningEffort="xhigh")
    model, = snap["availableModels"]
    assert [o["id"] for o in model["reasoningOptions"]] == ["low", "high"]
    assert snap["selectedModelID"] == "visible" and snap["selectedReasoningEffort"] == "high"
    a.call("turn.send", d.turn("test"))
    a.event("turnCompleted")
    assert (d.home / "effort").read_text() == "high"
