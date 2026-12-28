from daemon import Daemon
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
