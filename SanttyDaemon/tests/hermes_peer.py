#!/usr/bin/env python3
"""Offline Hermes ACP peer. A model pick may require a nested permission RPC."""
import json
from pathlib import Path
import sys

sid = "hermes-session"
models = ["provider:base", "provider:guarded"]


def send(**message):
    print(json.dumps(dict(jsonrpc="2.0", **message)), flush=True)


def update(event, **fields):
    send(method="session/update", params=dict(sessionId=sid, update=dict(sessionUpdate=event, **fields)))


def permission(tool):
    # Reuse the client's numeric ID on purpose. Requests have separate ID spaces.
    options = [dict(optionId="allow_once", name="Allow once", kind="allow_once"),
               dict(optionId="deny", name="Deny", kind="reject_once")]
    send(method="session/request_permission", id=req["id"],
         params=dict(sessionId=sid, toolCall=tool, options=options))
    answer = json.loads(sys.stdin.readline())
    assert answer["id"] == req["id"]
    return answer["result"]["outcome"]["optionId"]


assert len(sys.argv) == 1
for line in sys.stdin:
    req = json.loads(line)
    method, params = req["method"], req["params"]
    result = {}
    if method == "initialize":
        assert params["clientCapabilities"]["elicitation"] == {"form": {}}
        result = dict(protocolVersion=1, agentInfo=dict(name="hermes-agent", version="1.1.2"),
                      agentCapabilities=dict(loadSession=True, promptCapabilities=dict(image=True),
                                             sessionCapabilities=dict(resume={}, list={}, close={}, fork={})))
    elif method in ("session/new", "session/resume"):
        assert Path(params["cwd"]).samefile(Path.cwd())
        if method == "session/resume":
            assert params["sessionId"] == sid
            if Path("offline").exists():
                send(id=req["id"], error=dict(code=-32603, message="Gateway unavailable"))
                continue
        else:
            result["sessionId"] = sid
            with open("created", "a") as f:
                f.write("new\n")
        result.update(models=dict(currentModelId=models[0], availableModels=[
            dict(modelId=m, name=m) for m in models]),
            modes=dict(currentModeId="default", availableModes=[
                dict(id=m, name=m) for m in ("default", "accept_edits", "dont_ask")]))
        update("available_commands_update", availableCommands=[dict(name="status", description="Status")])
    elif method == "session/set_mode":
        assert params["modeId"] in ("default", "accept_edits")
        Path("mode").write_text(params["modeId"])
    elif method == "session/set_model":
        assert params["modelId"] == models[1]
        choice = permission(dict(toolCallId="model-confirm-1", kind="other", title="Switch model?",
                                 content=[dict(type="content", content=dict(type="text", text="Confirm switch"))]))
        if choice == "deny":
            send(id=req["id"], error=dict(code=-32603, message="model_switch_cancelled"))
            continue
        assert choice == "allow_once"
        update("config_option_update", configOptions=[dict(id="model", currentValue=models[1])])
    elif method == "session/prompt":
        assert params["sessionId"] == sid
        if params["prompt"][0]["text"] == "hold":
            turn_id = req["id"]
            continue
        update("agent_thought_chunk", content=dict(type="text", text="Checking"))
        assert permission(dict(toolCallId="perm-check-1", title="Run", kind="execute",
                               rawInput=dict(command="pwd", description="Show directory"))) == "allow_once"
        send(method="elicitation/create", id=23, params=dict(sessionId=sid, mode="form", message="Select",
             requestedSchema=dict(type="object", properties=dict(answer=dict(
                 type="array", items=dict(type="string", enum=["a", "b"]))), required=["answer"])))
        assert json.loads(sys.stdin.readline())["result"] == dict(action="accept", content=dict(answer=["b", "a"]))
        update("tool_call", toolCallId="edit", kind="edit", title="Edit", status="in_progress")
        update("tool_call_update", toolCallId="edit", status="completed",
               content=[dict(type="diff", path="demo", oldText="old", newText="new")])
        update("agent_message_chunk", content=dict(type="text", text="Done"))
        result = dict(stopReason="end_turn", usage=dict(inputTokens=12, outputTokens=3))
    elif method == "session/cancel":
        send(id=turn_id, result=dict(stopReason="cancelled"))
        continue
    elif method == "session/close":
        assert params["sessionId"] == sid
        Path("closed").touch()
    else:
        raise AssertionError(method)
    send(id=req["id"], result=result)
