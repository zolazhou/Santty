use serde_json::{Value, json};
use std::{
    fs,
    io::{BufRead, BufReader, Write},
    os::unix::{fs::PermissionsExt, net::UnixStream},
    process::{Command, Stdio},
    time::Duration,
};
use tempfile::TempDir;
const BIN: &str = env!("CARGO_BIN_EXE_santtyd");
struct Home(TempDir);
impl Home {
    fn cli(&self) -> Command {
        let mut cmd = Command::new(BIN);
        cmd.env("HOME", self.0.path())
            .env("SANTTY_HOME", self.0.path())
            .env_remove("SANTTY_DAEMON_SOCKET")
            .env_remove("SANTTY_DAEMON_DATA_DIR");
        cmd
    }
    fn run(&self, args: &[&str]) -> String {
        let r = self.cli().args(args).output().unwrap();
        assert!(
            r.status.success(),
            "{args:?}: {}",
            String::from_utf8_lossy(&r.stderr)
        );
        String::from_utf8(r.stdout).unwrap()
    }
    fn call(&self, name: &str, params: Value) -> Value {
        let mut conn = UnixStream::connect(self.0.path().join("run/santtyd.sock")).unwrap();
        conn.set_read_timeout(Some(Duration::from_secs(4))).unwrap();
        writeln!(
            conn,
            "{}",
            json!({"jsonrpc":"2.0","id":7,"method":name,"params":params})
        )
        .unwrap();
        let reply: Value =
            serde_json::from_str(&BufReader::new(conn).lines().next().unwrap().unwrap()).unwrap();
        assert_eq!(reply["id"], 7);
        assert!(reply.get("result").is_some(), "{name}: {reply}");
        reply["result"].clone()
    }
}
impl Drop for Home {
    fn drop(&mut self) {
        let _ = self.cli().args(["stop", "--force"]).output();
    }
}
#[test]
fn lifecycle() {
    let home = Home(tempfile::tempdir().unwrap());
    assert!(home.run(&["--version"]).starts_with("santtyd "));
    assert_eq!(
        home.cli().arg("status").output().unwrap().status.code(),
        Some(1)
    );
    home.run(&["start"]);
    let status: Value =
        serde_json::from_str(&home.run(&["status", "--json", "--providers"])).unwrap();
    for (name, mode) in [
        ("run", 0o700),
        ("run/santtyd.sock", 0o600),
        ("run/santtyd.lock", 0o600),
        ("run/mobile-server.json", 0o600),
        ("threads", 0o700),
        ("threads/threads.sqlite", 0o600),
        ("threads/threads.sqlite-wal", 0o600),
        ("threads/threads.sqlite-shm", 0o600),
    ] {
        let meta = fs::metadata(home.0.path().join(name)).unwrap();
        assert_eq!(meta.permissions().mode() & 0o777, mode, "{name}");
    }
    assert_eq!(status["running"], true);
    assert!(!home.cli().arg("run").output().unwrap().status.success());
    let mut proc = home
        .cli()
        .arg("--connect")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    writeln!(
        proc.stdin.take().unwrap(),
        "{}",
        json!({"jsonrpc":"2.0","id":1,"method":"daemon.hello"})
    )
    .unwrap();
    let out = proc.wait_with_output().unwrap();
    let v: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["result"], status["info"]);
    assert_eq!(v["result"]["protocolVersion"], 2);
    home.run(&["restart"]);
    assert_ne!(
        home.call("daemon.hello", Value::Null)["daemonID"],
        v["result"]["daemonID"]
    );
    let mut bridge = home
        .cli()
        .arg("connect")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut held = bridge.stdin.take().unwrap();
    writeln!(
        held,
        "{}",
        json!({"jsonrpc":"2.0","method":"daemon.hello","id":17})
    )
    .unwrap();
    let mut line = String::new();
    BufReader::new(bridge.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert_eq!(serde_json::from_str::<Value>(&line).unwrap()["id"], 17);
    home.run(&["stop", "--drain"]);
    for _ in 0..100 {
        if bridge.try_wait().unwrap().is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let exited = bridge.try_wait().unwrap();
    drop(held);
    assert!(
        exited.is_some_and(|status| status.success()),
        "bridge waited on stdin"
    );
    assert!(!home.0.path().join("run/santtyd.sock").exists());
}
#[test]
fn swift_sqlite_and_files() {
    let home = Home(tempfile::tempdir().unwrap());
    let dir = home.0.path().join("threads");
    fs::create_dir(&dir).unwrap();
    let db = dir.join("threads.sqlite");
    fs::write(
        &db,
        include_bytes!("../../contracts/corpus/sqlite/threads.sqlite"),
    )
    .unwrap();
    fs::write(
        dir.join("model-catalog.json"),
        include_bytes!("../../contracts/corpus/files/model-catalog.json"),
    )
    .unwrap();
    let expected: Value =
        serde_json::from_str(include_str!("../../contracts/corpus/sqlite/expected.json")).unwrap();
    home.run(&["start"]);
    assert_eq!(
        fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(&db).unwrap().permissions().mode() & 0o777,
        0o600
    );
    for (q, k) in [
        ("", "allSummaries"),
        ("migration", "ftsQueryMigration"),
        ("Forked", "ftsQueryForked"),
    ] {
        assert_eq!(
            home.call(
                "thread.list",
                json!({"includeAllDirectories":true,"query":q})
            ),
            expected[k]
        );
    }
    for key in ["thread1", "thread2"] {
        let thread = &expected[key];
        let params = json!({"threadID":thread["summary"]["id"]});
        assert_eq!(&home.call("thread.get", params.clone()), thread);
        home.call("thread.save", thread.clone());
        assert_eq!(&home.call("thread.get", params), thread);
    }
    let id = expected["thread1"]["summary"]["id"].as_str().unwrap();
    for (tools, key) in [
        (true, "thread1ReadWithTools"),
        (false, "thread1ReadNoTools"),
    ] {
        assert_eq!(
            home.call("thread.read", json!({"threadID":id,"includeTools":tools})),
            expected[key]
        );
    }
    let child = home.call(
        "thread.fork",
        json!({"threadID":id,"throughTurnID":"turn-1"}),
    );
    let p = json!({"threadID":child["id"]});
    home.call("thread.togglePin", p.clone());
    let catalog: Value = serde_json::from_str(include_str!(
        "../../contracts/corpus/files/model-catalog-expected.json"
    ))
    .unwrap();
    assert_eq!(home.call("models.catalog", Value::Null), catalog);
    home.call(
        "models.setFavorite",
        json!({"providerID":"codex","modelID":"gpt-5.4","isFavorite":false}),
    );
    let upload = home.call(
        "attachment.upload",
        json!({"filename":"test.png","base64Data":"iVBORw=="}),
    );
    let attachment = &upload["attachment"]["attachmentID"];
    assert_eq!(
        home.call("attachment.get", json!({"pathOrID":attachment}))["base64Data"],
        "iVBORw=="
    );
    assert_eq!(
        home.call("attachment.get", json!({"pathOrID":"../threads.sqlite"})),
        json!({})
    );
    home.run(&["restart"]);
    assert_eq!(
        home.call("models.catalog", Value::Null)["favorites"],
        json!([])
    );
    let fork = home.call("thread.get", p.clone());
    assert_eq!(fork["forkOrigin"]["threadID"], id);
    assert_eq!(fork["summary"]["isPinned"], true);
    assert_eq!(fork["providerBindings"], json!({}));
    home.call("thread.delete", p.clone());
    assert!(home.call("thread.get", p).is_null());
    home.run(&["stop"]);
    assert_eq!(
        serde_json::from_str::<Value>(&home.run(&["thread", "read", id, "--json"])).unwrap(),
        expected["thread1ReadNoTools"]
    );
}
#[test]
fn workspace_projection_is_read_only() {
    let home = Home(tempfile::tempdir().unwrap());
    let dir = home.0.path().join("workspace");
    fs::create_dir(&dir).unwrap();
    let path = dir.join("workspace.json");
    let original = include_bytes!("../../contracts/corpus/files/workspace-v10.json");
    fs::write(&path, original).unwrap();
    let expected: Value = serde_json::from_str(include_str!(
        "../../contracts/corpus/files/workspace-v10-expected.json"
    ))
    .unwrap();
    home.run(&["start"]);
    let mut actual = home.call("workspace.snapshot", Value::Null);
    actual["updatedAtMs"] = json!(0);
    assert_eq!(actual, expected);
    assert_eq!(fs::read(&path).unwrap(), original);
    assert!(!dir.join("workspace.json.lock").exists());
    let mut stream = UnixStream::connect(home.0.path().join("run/santtyd.sock")).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(6)))
        .unwrap();
    writeln!(
        stream,
        "{}",
        json!({"id":1,"jsonrpc":"2.0","method":"workspace.subscribe"})
    )
    .unwrap();
    let mut lines = BufReader::new(stream).lines();
    let first: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
    assert_eq!(first["result"]["revision"], 1);
    let mut value: Value = serde_json::from_slice(original).unwrap();
    value["localWorkspaceName"] = json!("changed");
    fs::write(dir.join("new"), value.to_string()).unwrap();
    fs::rename(dir.join("new"), &path).unwrap();
    let next: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
    assert_eq!(next["method"], "workspaces.updated");
    assert_eq!(next["params"]["workspaces"][0]["name"], "changed");
    assert!(!dir.join("workspace.json.lock").exists());
}

#[tokio::test]
async fn mobile_pair_auth_and_revoke() {
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::{
        connect_async,
        tungstenite::{Message, client::IntoClientRequest},
    };
    let home = Home(tempfile::tempdir().unwrap());
    let hc = home.0.path().join("hc");
    fs::write(&hc, include_bytes!("hc.py")).unwrap();
    fs::set_permissions(&hc, fs::Permissions::from_mode(0o700)).unwrap();
    assert!(
        home.cli()
            .env("PATH", format!("{}:/usr/bin", home.0.path().display()))
            .arg("start")
            .status()
            .unwrap()
            .success()
    );

    let status = home.call(
        "mobile.configure",
        json!({"enabled":true,"bindHost":"127.0.0.1","port":0}),
    );
    assert_eq!(status["listening"], true);
    let addr = format!("127.0.0.1:{}", status["port"]);
    let client = reqwest::Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let health = client
        .get(format!("http://{addr}/health"))
        .send()
        .await
        .unwrap()
        .json::<Value>()
        .await
        .unwrap();
    assert_eq!(health["protocolVersion"], 2);
    let invalidated = home.call("mobile.pair.create", Value::Null);
    for code in [
        "invalid",
        "invalid",
        "invalid",
        "invalid",
        "invalid",
        invalidated["payload"]["pairingCode"].as_str().unwrap(),
    ] {
        let response = client
            .post(format!("http://{addr}/pair"))
            .json(&json!({"pairingCode":code,"deviceName":"Test"}))
            .send()
            .await
            .unwrap();
        assert_eq!(response.status(), 401);
    }
    let pairing = home.call("mobile.pair.create", Value::Null);
    let pair = || {
        client
            .post(format!("http://{addr}/pair"))
            .json(&json!({"pairingCode":pairing["payload"]["pairingCode"],"deviceName":"Test"}))
    };
    let paired = pair().send().await.unwrap().json::<Value>().await.unwrap();
    assert_eq!(paired["hostID"], status["hostID"]);
    assert_eq!(pair().send().await.unwrap().status(), 401);
    let token = paired["token"].as_str().unwrap();
    let disk = fs::read_to_string(home.0.path().join("run/mobile-server.json")).unwrap();
    assert!(!disk.contains(token));
    let req = || {
        let mut req = format!("ws://{addr}/ws").into_client_request().unwrap();
        req.headers_mut()
            .insert("authorization", format!("Bearer {token}").parse().unwrap());
        req
    };
    let (mut ws, _) = connect_async(req()).await.unwrap();
    let agent = home.0.path().join("opencode");
    fs::write(
        &agent,
        concat!("#!/usr/bin/env python3\n", include_str!("interactive.py")),
    )
    .unwrap();
    fs::set_permissions(&agent, fs::Permissions::from_mode(0o700)).unwrap();
    let mut desktop = UnixStream::connect(home.0.path().join("run/santtyd.sock")).unwrap();
    desktop
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    writeln!(
        desktop,
        "{}",
        json!({"jsonrpc":"2.0","id":1,"method":"sessions.subscribe"})
    )
    .unwrap();
    let mut lines = BufReader::new(desktop).lines();
    let mut next = || serde_json::from_str::<Value>(&lines.next().unwrap().unwrap()).unwrap();
    assert_eq!(next()["result"], json!([]));
    let thread = "11111111-2222-4333-8444-555555555555";
    let ensure = json!({"threadID":thread,
        "launchSpec":{"providerID":"opencode"}, "workingDirectory":"~","permissionMode":"ask"});
    for (method, params) in [
        ("session.ensure", ensure),
        ("session.stop", json!({"threadID":thread})),
    ] {
        ws.send(Message::text(
            json!({"jsonrpc":"2.0","id":2,"method":method,"params":params}).to_string(),
        ))
        .await
        .unwrap();
        let reply: Value =
            serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
        assert!(reply.get("result").is_some(), "{reply}");
        if method == "session.ensure" {
            let session = home.call("session.list", Value::Null);
            assert!(session[0].get("mobilePaneTarget").is_none());
            assert_eq!(session[0]["threadID"], thread);
        }
    }
    let stopped = std::iter::repeat_with(next)
        .take(12)
        .find(|v| v["method"] == "session.mobileStopped")
        .unwrap();
    assert_eq!(stopped["params"]["threadID"], thread);
    assert_eq!(home.call("session.list", Value::Null), json!([]));
    for method in [
        "daemon.hello",
        "mobile.status",
        "daemon.drain",
        "mobile.endpoints",
    ] {
        ws.send(Message::text(
            json!({"jsonrpc":"2.0","id":3,"method":method}).to_string(),
        ))
        .await
        .unwrap();
        let reply: Value =
            serde_json::from_str(ws.next().await.unwrap().unwrap().to_text().unwrap()).unwrap();
        if matches!(method, "mobile.status" | "daemon.drain") {
            assert_eq!(reply["error"]["kind"], "unauthorized")
        } else {
            assert_eq!(reply["result"]["hostID"], paired["hostID"])
        }
    }
    let pane = "66666666-7777-4888-8999-AAAAAAAAAAAA";
    for (method, params) in [
        (
            "herdr.terminal.list",
            json!({"coreID":"local","includeFinished":true,"paneID":pane}),
        ),
        (
            "herdr.terminal.run",
            json!({"expectedCoreID":"replaced","paneID":pane}),
        ),
    ] {
        ws.send(Message::text(
            json!({"jsonrpc":"2.0","id":4,"method":method,"params":params}).to_string(),
        ))
        .await
        .unwrap();
        let reply: Value =
            serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
        if method == "herdr.terminal.list" {
            assert_eq!(reply["result"]["paneID"], pane);
            assert_eq!(reply["result"]["terminals"][0]["address"], "t1");
        } else {
            assert!(reply["error"].is_object());
        }
    }
    use santty_daemon_proto::HerdrBridgeFrame;
    tokio::time::timeout(Duration::from_secs(6),async{
    ws.send(Message::text(json!({"jsonrpc":"2.0","id":4,"method":"herdr.terminal.attach","params":{"coreID":"local","address":"t1","remote":false,"cols":80,"rows":24,"historyLines":0,"observe":false}}).to_string())).await.unwrap();
    let attached:Value=serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(attached["result"]["channel"],1);
    let first=HerdrBridgeFrame::decode(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(first.channel,1);assert_eq!(first.payload,b"hello");
    let credit=HerdrBridgeFrame{channel:1,kind:1,payload:5u32.to_le_bytes().to_vec()};
    let (mut other,_)=connect_async(req()).await.unwrap();
    other.send(Message::binary(credit.encode().unwrap())).await.unwrap();
    assert!(!matches!(other.next().await,Some(Ok(Message::Binary(_)))));
    ws.send(Message::binary(credit.encode().unwrap())).await.unwrap();
    let ack=HerdrBridgeFrame::decode(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(ack.payload,b"ack");
    ws.send(Message::text(json!({"jsonrpc":"2.0","id":6,"method":"herdr.terminal.detach","params":{"channel":1}}).to_string())).await.unwrap();
    let detached:Value=serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(detached["result"]["ok"],true);
    // A late credit must not disconnect the other subscriptions on this socket.
    ws.send(Message::binary(credit.encode().unwrap())).await.unwrap();
    ws.send(Message::text(json!({"jsonrpc":"2.0","id":5,"method":"herdr.events.subscribe"}).to_string())).await.unwrap();
    let snap:Value=serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(snap["result"]["kind"],"snapshot");
    let event:Value=serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(event["method"],"herdr.event");assert_eq!(event["params"]["terminal"]["title"],"New");
    let lost:Value=serde_json::from_slice(&ws.next().await.unwrap().unwrap().into_data()).unwrap();
    assert_eq!(lost["params"]["terminal"]["state"],"live");
    assert_eq!(lost["params"]["terminal"]["reason"],"disconnected");
    }).await.unwrap();
    home.call(
        "mobile.device.revoke",
        json!({"deviceID":paired["deviceID"]}),
    );
    let closed = tokio::time::timeout(Duration::from_secs(3), ws.next())
        .await
        .unwrap();
    assert!(matches!(
        closed,
        None | Some(Err(_)) | Some(Ok(Message::Close(_)))
    ));
    assert!(connect_async(req()).await.is_err());
    home.call("mobile.configure", json!({"enabled":false}));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_encrypted_relay() {
    use clap::Parser;
    use futures_util::{SinkExt, StreamExt};
    use santty_relay_proto::{decode_base64url, e2e::ClientHandshake};
    use std::net::SocketAddr;
    use tokio_tungstenite::{
        connect_async,
        tungstenite::{Message, client::IntoClientRequest},
    };
    let cfg = santty_relay::config::RelayConfig::parse_from([
        "relay",
        "--host-tokens",
        "test-host",
        "--client-tokens",
        "test-client",
        "--require-client-token",
        "--rate-limit-per-min",
        "0",
    ]);
    let (router, hub) = santty_relay::server::build_router(cfg);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let relay = tokio::spawn(async move {
        axum::serve(
            listener,
            router.into_make_service_with_connect_info::<SocketAddr>(),
        )
        .await
        .unwrap()
    });
    let home = Home(tempfile::tempdir().unwrap());
    home.run(&["start"]);
    let status=home.call("mobile.configure",json!({"enabled":true,"bindHost":"127.0.0.1","port":0,"relayEnabled":true,"relayURL":format!("http://{addr}"),"relayHostToken":"test-host","relayClientToken":"test-client"}));
    let pk = ed25519_dalek::VerifyingKey::from_bytes(
        &decode_base64url(status["hostPubKey"].as_str().unwrap())
            .unwrap()
            .try_into()
            .unwrap(),
    )
    .unwrap();
    let host = status["relayHostID"].as_str().unwrap();
    tokio::time::timeout(Duration::from_secs(12), async {
        while home.call("mobile.status", Value::Null)["relay"]["state"] != "connected" {
            tokio::time::sleep(Duration::from_millis(50)).await
        }
        let open = |pair: bool| async move {
            let mode = if pair { "pair" } else { "ws" };
            let mut req = format!("ws://{addr}/v1/hosts/{host}/ws?mode={mode}")
                .into_client_request()
                .unwrap();
            req.headers_mut()
                .insert("X-Santty-Relay-Token", "test-client".parse().unwrap());
            let (mut ws, _) = connect_async(req).await.unwrap();
            let h = ClientHandshake::begin(pair);
            ws.send(Message::binary(h.bytes().to_vec())).await.unwrap();
            let sh = ws.next().await.unwrap().unwrap().into_data();
            let cipher = h.finish(&sh, &pk).unwrap();
            (ws, cipher)
        };
        let pairing = home.call("mobile.pair.create", Value::Null);
        let (mut pair, mut cipher) = open(true).await;
        let req =
            json!({"pairingCode":pairing["payload"]["pairingCode"],"deviceName":"Relay Test"});
        pair.send(Message::binary(
            cipher.seal(4, req.to_string().as_bytes()).unwrap(),
        ))
        .await
        .unwrap();
        let (kind, data) = cipher
            .open(&pair.next().await.unwrap().unwrap().into_data())
            .unwrap();
        assert_eq!(kind, 5);
        let token = serde_json::from_slice::<Value>(&data).unwrap()["token"].clone();
        let check = async |id: u64| {
            let (mut ws, mut cipher) = open(false).await;
            let auth = json!({"token":token});
            ws.send(Message::binary(
                cipher.seal(1, auth.to_string().as_bytes()).unwrap(),
            ))
            .await
            .unwrap();
            let (kind, _) = cipher
                .open(&ws.next().await.unwrap().unwrap().into_data())
                .unwrap();
            assert_eq!(kind, 2);
            let req = json!({"jsonrpc":"2.0","method":"daemon.hello","id":id});
            ws.send(Message::binary(
                cipher.seal(16, req.to_string().as_bytes()).unwrap(),
            ))
            .await
            .unwrap();
            let (kind, data) = cipher
                .open(&ws.next().await.unwrap().unwrap().into_data())
                .unwrap();
            assert_eq!(kind, 16);
            let v: Value = serde_json::from_slice(&data).unwrap();
            assert_eq!(v["id"], id);
            assert_eq!(v["result"]["hostID"], status["hostID"]);
        };
        tokio::join!(check(1), check(2));

        // Force a host disconnect without restarting the daemon. Wait for the
        // original identity to reconnect and open a brand new encrypted stream.
        let (replacement, mut control) = hub
            .register_host(host.into(), "replacement".into(), None)
            .await
            .unwrap();
        control.recv().await.expect("replacement superseded");
        assert!(hub.is_host_online(host));
        drop(replacement);
        check(3).await;
    })
    .await
    .unwrap();
    relay.abort();
}

#[test]
fn probe_provider_models_from_swift_transcripts() {
    let doc: Value = serde_json::from_str(include_str!(
        "../../contracts/corpus/replay/adapter_transcripts.json"
    ))
    .unwrap();
    for fixture in doc.as_array().unwrap() {
        let home = Home(tempfile::tempdir().unwrap());
        let exe = match fixture["adapter"].as_str().unwrap() {
            "acp" => "agy",
            "pi" => "pi",
            "codex" => "codex",
            _ => panic!(),
        };
        let path = home.0.path().join(exe);
        fs::write(&path, include_bytes!("provider.py")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700)).unwrap();
        fs::write(
            home.0.path().join("responses.json"),
            fixture["responsesByTrigger"].to_string(),
        )
        .unwrap();
        assert!(
            home.cli()
                .env("PATH", format!("{}:/usr/bin", home.0.path().display()))
                .arg("start")
                .status()
                .unwrap()
                .success()
        );
        let id = fixture["providerID"].as_str().unwrap();
        let result = home.call("models.probe", json!({"providerID":id}));
        assert_eq!(
            result["modelsByProvider"][id],
            fixture["expectedEvents"][0]["sessionReady"]["models"]
        );
    }
}

#[test]
fn occupied_gateway_port_keeps_local_management_available() {
    let home = Home(tempfile::tempdir().unwrap());
    home.run(&["start"]);
    let cfg = home.call(
        "mobile.configure",
        json!({"enabled":true,"bindHost":"127.0.0.1","port":0}),
    );
    home.run(&["stop"]);
    // The socket file can disappear just before the gateway listener closes.
    let addr = ("127.0.0.1", cfg["port"].as_u64().unwrap() as u16);
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    let listener = loop {
        match std::net::TcpListener::bind(addr) {
            Ok(listener) => break listener,
            Err(e)
                if e.kind() == std::io::ErrorKind::AddrInUse
                    && std::time::Instant::now() < deadline =>
            {
                std::thread::sleep(std::time::Duration::from_millis(20))
            }
            Err(e) => panic!("bind test gateway: {e}"),
        }
    };
    home.run(&["start"]);
    let failed = home.call("mobile.status", Value::Null);
    assert_eq!(failed["listening"], false);
    assert!(failed["lastError"].is_string());
    drop(listener);
    let recovered = home.call("mobile.configure", json!({"enabled":true}));
    assert_eq!(recovered["listening"], true);
    assert!(recovered.get("lastError").is_none());
    assert_eq!(recovered["hostID"], cfg["hostID"]);
}

#[test]
fn atomic_update_and_restart() {
    let home = Home(tempfile::tempdir().unwrap());
    let binary = home.0.path().join("santtyd");
    fs::copy(BIN, &binary).unwrap();
    let run = |args: &[&str]| {
        Command::new(&binary)
            .env("SANTTY_HOME", home.0.path())
            .env_remove("SANTTY_DAEMON_SOCKET")
            .env_remove("SANTTY_DAEMON_DATA_DIR")
            .args(args)
            .output()
            .unwrap()
    };
    assert!(run(&["start"]).status.success());
    let old = home.call("daemon.hello", Value::Null);
    let bad = home.0.path().join("bad");
    fs::write(&bad, b"invalid").unwrap();
    assert!(
        !run(&["update", "--from", bad.to_str().unwrap()])
            .status
            .success()
    );
    assert!(run(&["--version"]).status.success());
    assert_eq!(home.call("daemon.hello", Value::Null), old);
    let result = run(&["update", "--from", BIN]);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    assert_ne!(
        home.call("daemon.hello", Value::Null)["daemonID"],
        old["daemonID"]
    );
}
