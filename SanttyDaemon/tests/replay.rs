use anyhow::Result;
use santty_daemon_proto::dto::NativeAgentProtocolKind as Kind;
use santtyd::adapters::{Adapter, pi_diffs};
use serde_json::{Value, json};
use std::{process::Stdio, time::Duration};

#[tokio::test]
async fn replay_offline_provider_transcripts() -> Result<()> {
    let fixtures: Vec<Value> = serde_json::from_str(include_str!(
        "../../contracts/corpus/replay/adapter_transcripts.json"
    ))?;
    assert_eq!(fixtures.len(), 3);
    for mut fixture in fixtures {
        let kind = match fixture["adapter"].as_str().unwrap() {
            "acp" => Kind::Acp,
            "codex" => Kind::CodexAppServer,
            "pi" => Kind::PiRPC,
            _ => panic!(),
        };
        let home = tempfile::tempdir()?;
        std::fs::write(
            home.path().join("responses.json"),
            fixture["responsesByTrigger"].to_string(),
        )?;
        let mut child = tokio::process::Command::new("python3")
            .args(["-c", include_str!("provider.py")])
            .env("HOME", home.path())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let mut adapter = Adapter::new(&mut child, kind, fixture["providerID"].as_str().unwrap())?;
        let mut events = vec![];
        tokio::time::timeout(Duration::from_secs(5), async {
            events.push(
                adapter
                    .start(fixture["workingDirectory"].as_str().unwrap(), "test")
                    .await?,
            );
            adapter
                .prompt(
                    fixture["promptTurnID"].as_str().unwrap(),
                    fixture["promptText"].as_str().unwrap(),
                    |e| events.push(e),
                )
                .await
        })
        .await??;
        drop(adapter);
        assert!(child.wait().await?.success());
        // The frozen Swift transcripts predate Santty's four provider-independent policies.
        let caps = &mut fixture["expectedEvents"][0]["sessionReady"]["capabilities"];
        caps["supportsPermissionModes"] = json!(true);
        caps["supportedPermissionModes"] = json!(["ask", "autoEdit", "auto", "fullAccess"]);
        assert_eq!(
            json!(events),
            fixture["expectedEvents"],
            "{}",
            fixture["adapter"]
        );
    }
    Ok(())
}

#[test]
fn replay_pi_edits() -> Result<()> {
    let fixtures: Vec<Value> = serde_json::from_str(include_str!(
        "../../contracts/corpus/replay/pi_tool_diffs.json"
    ))?;
    for f in fixtures {
        let locations: Vec<String> = serde_json::from_value(f["locations"].clone())?;
        let diffs = pi_diffs(
            f["toolName"].as_str().unwrap(),
            &f["args"],
            &f["result"],
            &locations,
        );
        assert_eq!(json!(diffs), f["expectedDiffs"], "{}", f["name"]);
    }
    Ok(())
}
