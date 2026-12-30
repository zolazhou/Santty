mod manager;
mod session;
mod state;
use super::*;
use AgentSessionEvent as Event;
pub use manager::{Manager, Peer};
use santty_daemon_proto::{SwiftRefDate, UnixSecsF64};
use santtyd::adapters::{Adapter, platform};
use serde_json::from_value as parse;
use std::{
    collections::{HashMap, HashSet, VecDeque},
    sync::{Arc, Weak},
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::sync::{Mutex, mpsc, oneshot, watch};
type Store = Arc<Mutex<storage::Store>>;

#[derive(Debug)]
pub struct InactiveSession(SwiftUuid);

impl std::fmt::Display for InactiveSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "No active session for thread {}", self.0)
    }
}

impl std::error::Error for InactiveSession {}

fn now() -> SwiftRefDate {
    UnixSecsF64(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64(),
    )
    .into()
}
