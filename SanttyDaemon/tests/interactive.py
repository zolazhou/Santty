"""An offline peer whose next response depends on the answer received."""
import json
import os
import sys

kind = sys.argv[1]
assert os.environ["SANTTY_THREAD_ID"]
with open("starts", "a") as record:
    record.write(f"{kind}\n")


def send(**kwargs):
    print(json.dumps(kwargs), flush=True)


def reply(value):
    send(id=req["id"], **{"data" if kind == "piRPC" else "result": value})


def finish(cancel=False):
    if kind == "acp":
        send(id=turn_id, result={"stopReason": "cancelled" if cancel else "end_turn"})
    elif kind == "piRPC":
        send(type="agent_end", messages=[])
    else:
        send(method="turn/completed", params={"threadId": "thread", "turn": {
            "id": "remote", "status": "interrupted" if cancel else "completed"}})


for line in sys.stdin:
    req = json.loads(line)
    method = req.get("method", req.get("type"))
    if method == "initialize":
        reply({"agentCapabilities": {"loadSession": True}})
    elif method == "initialized":
        continue
    elif method in ("session/new", "session/load"):
        if method == "session/load":
            assert req["params"]["sessionId"] == "sid"
            open("resumed", "w").close()
        if os.path.exists("no-modes"):
            reply({"sessionId": "sid"})
            continue
        reply({"sessionId": "sid", "models": {"availableModels": [{"modelId": "test"}]},
               "modes": {"currentModeId": "default", "availableModes": [
                   {"id": m} for m in ("default", "accept-edits", "auto", "plan")]}})
    elif method == "session/set_mode":
        mode = req["params"]["modeId"]
        assert mode in ("default", "accept-edits", "auto")
        with open("mode", "w") as record:
            record.write(mode)
        reply({})
    elif method in ("thread/start", "thread/resume"):
        reply({"thread": {"id": "thread"}})
    elif method in ("model/list", "get_available_models", "set_model", "session/set_model",
                    "set_thinking_level", "switch_session"):
        reply({})
    elif method == "get_state":
        reply({"sessionFile": "pi.jsonl"})
    elif method == "get_session_stats":
        reply({"contextUsage": {"tokens": 17, "contextWindow": 200}, "cost": 0.125})
    elif method in ("account/rateLimits/read", "quota/status"):
        reply({"rateLimits": {"primary": {"usedPercent": 12, "windowDurationMins": 300}}})
    elif method in ("session/prompt", "turn/start", "prompt"):
        turn_id = req["id"]
        if kind == "codexAppServer":
            text = req["params"]["input"][0]["text"]
            reply({"turn": {"id": "remote"}})
        elif kind == "acp":
            text = req["params"]["prompt"][0]["text"]
        else:
            text = req["message"]
            reply({})
        if text == "meters":
            if kind == "acp":
                assert os.environ["MANAGED_OFFLINE"] == "yes"
                for update in [
                    {"sessionUpdate": "available_commands_update",
                     "availableCommands": [{"name": "offline-skill"}]},
                    {"sessionUpdate": "plan", "entries": [{"content": "demo", "status": "in_progress"}]},
                    {"sessionUpdate": "usage_update", "used": 17, "size": 200}
                ]:
                    send(method="session/update", params={"sessionId": "sid", "update": update})
                reply({"stopReason": "end_turn", "usage": {"input_tokens": 11, "outputTokens": 6}})
            elif kind == "piRPC":
                send(type="agent_end", messages=[{"role": "assistant", "usage": {"input": 11, "output": 6}}])
            else:
                send(method="turn/plan/updated", params={"threadId": "thread", "turnId": "remote",
                     "plan": [{"step": "demo", "status": "inProgress"}]})
                send(method="thread/tokenUsage/updated", params={"threadId": "thread", "turnId": "remote",
                     "tokenUsage": {"modelContextWindow": 200, "last": {"inputTokens": 11, "outputTokens": 6}}})
                finish()
            continue
        if text == "edit":
            os.rename("old", "new")
            with open("changed", "a") as f:
                f.write("added by turn\\n")
            with open("untracked", "w") as f:
                f.write("new file\\n")
        if text == "crash":
            sys.exit(2)
        elif text == "hold":
            continue
        elif text.startswith("check:"):
            _, action, *command = text.split(":", 2)
            tool = {"kind": action, "rawInput": {"Path": "src/new.swift"}}
            if action == "execute":
                tool["rawInput"] = {"CommandLine": command[0] if command else "pnpm test"}
            elif action == "bypass":
                tool = {"kind": "execute", "rawInput": {"CommandLine": command[0], "BypassSandbox": True}}
            options = [{"optionId": "deny", "name": "Deny", "kind": "reject_once"},
                       {"optionId": "permanent", "name": "Always", "kind": "allow_always"},
                       {"optionId": "once-42", "name": "Allow", "kind": "allow_once"}]
            send(id=74, method="session/request_permission", params={
                "sessionId": "sid", "toolCall": tool, "options": options})
        elif text.endswith("ask"):
            if kind == "acp":
                send(id=71, method="session/request_permission", params={
                    "reason": "check required", "toolCall": {"title": "run tests", "kind": "execute",
                    "rawInput": {"CommandLine": "pnpm test"}},
                    "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}]})
            elif kind == "piRPC":
                send(type="extension_ui_request", id="confirm", method="confirm", title="OK?")
            else:
                send(id=71, method="item/commandExecution/requestApproval", params={"threadId": "thread", "command": "swift test", "reason": "check required"})
        else:
            if kind == "acp":
                send(method="session/update", params={"sessionId": "sid", "update": {
                    "sessionUpdate": "agent_message_chunk", "content": {"text": "done"}}})
            finish()
    elif method in ("abort", "turn/interrupt", "session/cancel"):
        finish(True)
    elif req.get("id") == 74:
        assert req["result"]["outcome"] == {"outcome": "selected", "optionId": "once-42"}
        finish()
    elif req.get("id") in (71, "confirm"):
        if kind == "piRPC":
            assert req["confirmed"]
            send(type="extension_ui_request", method="input", title="Name", id="name")
        else:
            if kind == "acp":
                assert req["result"]["outcome"]["optionId"] == "allow"
            else:
                assert req["result"]["decision"] == "accept"
            send(id=72, method="item/tool/requestUserInput" if kind != "acp" else "ask_question",
                 params={"questions": [{"id": "name", "question": "Name?"}]})
    elif req.get("id") in (72, "name"):
        if kind == "piRPC":
            assert req["value"] == "test"
        else:
            assert req["result"]["answers"]["name"]["answers"] == ["test"]
        if kind == "acp":
            send(id=73, method="elicitation/create", params={
                "mode": "form", "message": "Choose a database", "requestedSchema": {"properties": {
                    "q1": {"title": "Which database?", "type": "string",
                           "oneOf": [{"const": "1", "title": "SQLite"}, {"const": "2", "title": "PostgreSQL"}]},
                    "q1_other": {"type": "string", "title": "Other", "description": "Specify another database"}
                }}})
        else:
            finish()
    elif req.get("id") == 73:
        assert req["result"] == {"action": "accept", "content": {"q1_other": "DuckDB"}}
        finish()
    else:
        raise AssertionError(req)
