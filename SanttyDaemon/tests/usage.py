from daemon import Daemon
from pathlib import Path
import json

for kind in ["acp", "codexAppServer", "piRPC"]:
    with Daemon() as d:
        params = d.ensure(kind)
        if kind == "acp":
            manifest = d.home / "adapters/offline/manifest.json"
            manifest.parent.mkdir(parents=True)
            spec = params["launchSpec"]
            manifest.write_text(json.dumps(dict(id="offline", name="Offline",
                executablePath=spec["executableName"], arguments=spec["defaultArguments"],
                environment={"MANAGED_OFFLINE": "yes"})))
            spec.update(providerID="offline", executableName="unavailable-standalone", defaultArguments=[])
            skill = d.home / ".agents/skills/local/SKILL.md"
            skill.parent.mkdir(parents=True)
            skill.write_text("---\nname: offline-skill\n---\n")
        a = d.start()
        if kind == "acp":
            providers = a.call("providers.list")
            assert any(p["providerID"] == "offline" and p["isManagedAdapter"] and p["installed"]
                       for p in providers)
        a.call("session.ensure", params)
        a.call("session.subscribe", d.id)
        a.call("turn.send", d.turn("meters"))
        if kind == "acp":
            commands = a.event("commandsUpdated")["event"]["commandsUpdated"]["_0"]
            assert commands[0]["kind"] == "skill"
        if kind != "piRPC":
            plan = a.event("planUpdated")["event"]["planUpdated"]["entries"]
            assert plan[0]["content"] == "demo" and plan[0]["status"] == "inProgress"
        context = a.event("contextUsageUpdated")["event"]["contextUsageUpdated"]["_0"]
        assert context["usedTokens"] == 17 and context["contextWindow"] == 200
        usage = a.event("turnCompleted")["event"]["turnCompleted"]["usage"]
        assert usage == {"inputTokens": 11, "outputTokens": 6}
        assert a.call("thread.get", d.id)["turns"][0]["usage"] == usage
        a.call("session.stop", d.id)

# The composer can request a refresh only after it has received a first snapshot.
with Daemon() as d:
    agy = d.home / "agy"
    agy.write_text("""#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] == ["usage", "--json"]:
    assert os.environ["AGY_PROFILE"] == "offline"
    with open("reads", "a") as reads:
        reads.write("1")
    bucket = dict(id="gemini-weekly", window="weekly", remaining_fraction=0.75)
    print(json.dumps(dict(command=dict(data=dict(groups=[dict(buckets=[bucket])])))))
else:
    assert sys.argv[1:] == ["acp", "--stdio"]
    os.execv(sys.executable, [sys.executable, "provider.py"])
""")
    (d.home / "provider.py").write_bytes(Path("provider.py").read_bytes())
    agy.chmod(0o700)
    init = {"agentInfo": {"version": "1.6.5"}}
    replies = {
        "initialize": [{"result": init}],
        "session/new": [{"result": {"sessionId": "sid"}}],
        "session/load": [{"result": {"sessionId": "sid"}}],
        "session/prompt": [{"result": {"stopReason": "end_turn"}}],
    }
    (d.home / "responses.json").write_text(json.dumps(replies))
    params = d.ensure()
    params["launchSpec"].update(providerID="antigravity", executableName=str(agy),
                                defaultArguments=["acp", "--stdio"],
                                extraEnvironment=dict(AGY_PROFILE="offline"))
    a = d.start()

    def first_usage():
        a.call("session.ensure", params)
        snap = a.call("session.subscribe", d.id)["snapshot"]
        usage = snap.get("subscriptionUsage") or a.event("subscriptionUsageUpdated")["event"]["subscriptionUsageUpdated"]["_0"]
        return usage["windows"][0]["usedPercent"]

    assert first_usage() == 25
    a.call("turn.send", d.turn("short"))
    a.event("turnCompleted")
    a.call("session.refreshSubscriptionUsage", d.id)
    a.event("subscriptionUsageUpdated")
    assert (d.home / "reads").read_text() == "11"
    a.call("session.stop", d.id)

    # A native ACP quota capability takes precedence over spawning the CLI.
    init["agentCapabilities"] = {"quota": {}}
    meter = dict(meterId="weekly", usedPercent=42)
    replies["quota/status"] = [{"result": {"pools": [dict(poolId="p", meters=[meter])]}}]
    (d.home / "responses.json").write_text(json.dumps(replies))
    assert first_usage() == 42
    assert (d.home / "reads").read_text() == "11"
    a.call("session.stop", d.id)
