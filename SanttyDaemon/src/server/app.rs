use super::*;
use std::collections::HashMap;
use tokio::sync::{mpsc, oneshot};

struct Call {
    relay: bool,
    request: Value,
    reply: oneshot::Sender<Value>,
}

struct Route {
    app: SwiftUuid,
    instance: SwiftUuid,
    relay: bool,
    tx: mpsc::Sender<Call>,
}

#[derive(Default)]
pub(super) struct Routes(Mutex<Vec<Route>>);

#[derive(Default)]
pub(super) struct Peer {
    rx: Option<mpsc::Receiver<Call>>,
    pending: HashMap<SwiftUuid, oneshot::Sender<Value>>,
    pub relay: bool,
}

fn failure(code: &str, message: &str) -> Value {
    json!({"version":2,"errorCode":code,"error":message})
}

impl Peer {
    pub async fn next(&mut self) -> Option<Value> {
        let Some(rx) = &mut self.rx else {
            return std::future::pending().await;
        };
        loop {
            let call = rx.recv().await?;
            self.pending.retain(|_, tx| !tx.is_closed());
            if call.reply.is_closed() {
                continue;
            }
            if self.pending.len() >= 32 {
                let _ = call.reply.send(failure("busy", "App is busy"));
                continue;
            }
            let id = SwiftUuid::random();
            self.pending.insert(id, call.reply);
            return Some(
                json!({"jsonrpc":"2.0","method":"app.request","params":{"id":id,"request":call.request,"relay":call.relay}}),
            );
        }
    }
    pub async fn request(&mut self, routes: &Routes, method: &str, params: Value) -> Result<Value> {
        let mut entries = routes.0.lock().await;
        entries.retain(|r| !r.tx.is_closed());
        match method {
            "app.register" => {
                if params["disabled"] == true {
                    self.rx = None;
                    return Ok(json!({"ok":true}));
                }
                let app = serde_json::from_value(params["appID"].clone())?;
                let instance = serde_json::from_value(params["instanceID"].clone())?;
                let (tx, rx) = mpsc::channel(16);
                // Keep pending replies when permissions change on the same connection.
                self.rx = Some(rx);
                entries.push(Route {
                    app,
                    instance,
                    relay: params["relay"] == true,
                    tx,
                });
            }
            "app.respond" => {
                let id: SwiftUuid = serde_json::from_value(params["id"].clone())?;
                let tx = self.pending.remove(&id).context("Unknown app request")?;
                ensure!(
                    params["response"].to_string().len() <= 2 * 1024 * 1024,
                    "Response exceeds 2 MiB"
                );
                let _ = tx.send(params["response"].clone());
            }
            "app.list" => {
                return Ok(Value::Array(
                    entries
                        .iter()
                        .filter(|r| !self.relay || r.relay)
                        .map(|r| json!({"appID":r.app,"instanceID":r.instance}))
                        .collect(),
                ));
            }
            "app.invoke" => {
                ensure!(
                    self.rx.is_none(),
                    "Use a separate connection for app.invoke"
                );
                let target: Option<SwiftUuid> = serde_json::from_value(params["target"].clone())?;
                let request = &params["request"];
                ensure!(
                    request.is_object() && request.to_string().len() <= 512 * 1024,
                    "Invalid app request"
                );
                let mut matches = entries.iter().filter(|r| {
                    (!self.relay || r.relay)
                        && target.is_none_or(|id| id == r.app || id == r.instance)
                });
                let Some(route) = matches.next() else {
                    return Ok(failure(
                        "target_unavailable",
                        "No authorized Santty app is connected",
                    ));
                };
                if matches.next().is_some() {
                    return Ok(failure(
                        "ambiguous_target",
                        "Multiple apps connected. Use --target app:<instance-id>",
                    ));
                }
                let (reply, rx) = oneshot::channel();
                if route
                    .tx
                    .try_send(Call {
                        relay: self.relay,
                        request: request.clone(),
                        reply,
                    })
                    .is_err()
                {
                    return Ok(failure("busy", "App unavailable or busy"));
                }
                drop(entries);
                return Ok(match timeout(Duration::from_secs(30), rx).await {
                    Ok(Ok(v)) => v,
                    _ => failure(
                        "result_unknown",
                        "App disconnected or timed out. Inspect state before retrying.",
                    ),
                });
            }
            _ => bail!("Method not found"),
        }
        Ok(json!({"ok":true}))
    }
}
