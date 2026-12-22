use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::time::Duration;

use dashmap::DashMap;
use tokio::sync::{Mutex, Notify, mpsc, oneshot};

use crate::config::RelayConfig;
use crate::protocol::{TunnelFrame, close_code};

#[derive(Debug)]
pub enum HostOutbound {
    Frame(TunnelFrame),
    Close { code: u16, reason: String },
}

#[derive(Debug)]
pub enum ClientInbound {
    Data(Vec<u8>),
    Close { code: u16, reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenStreamError {
    HostOffline,
    TooManyStreams,
    OpenTimeout,
    Rejected { code: u16, reason: String },
    TunnelClosed,
}

impl OpenStreamError {
    pub fn close_code(&self) -> u16 {
        match self {
            Self::HostOffline | Self::TunnelClosed => close_code::HOST_OFFLINE,
            Self::TooManyStreams => close_code::TOO_MANY_STREAMS,
            Self::OpenTimeout => close_code::OPEN_TIMEOUT,
            Self::Rejected { code, .. } => *code,
        }
    }

    pub fn message(&self) -> String {
        match self {
            Self::HostOffline => "host is offline".to_string(),
            Self::TooManyStreams => "host reached max concurrent client streams".to_string(),
            Self::OpenTimeout => "host timed out opening stream".to_string(),
            Self::Rejected { reason, .. } => {
                if reason.is_empty() {
                    "host rejected stream".to_string()
                } else {
                    reason.clone()
                }
            }
            Self::TunnelClosed => "host tunnel closed".to_string(),
        }
    }
}

/// Async byte-credit gate for Client -> Host flow control.
struct CreditGate {
    available: AtomicUsize,
    closed: AtomicBool,
    notify: Notify,
}

impl CreditGate {
    fn new(initial_bytes: usize) -> Self {
        Self {
            available: AtomicUsize::new(initial_bytes),
            closed: AtomicBool::new(false),
            notify: Notify::new(),
        }
    }

    fn grant(&self, bytes: usize) {
        if bytes == 0 {
            return;
        }
        self.available.fetch_add(bytes, Ordering::AcqRel);
        self.notify.notify_waiters();
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.notify.notify_waiters();
    }

    async fn acquire(&self, bytes: usize) -> bool {
        if bytes == 0 {
            return !self.closed.load(Ordering::Acquire);
        }
        loop {
            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            let current = self.available.load(Ordering::Acquire);
            if current >= bytes {
                if self
                    .available
                    .compare_exchange_weak(
                        current,
                        current - bytes,
                        Ordering::AcqRel,
                        Ordering::Acquire,
                    )
                    .is_ok()
                {
                    return true;
                }
                continue;
            }
            // Wait until either credit is granted or stream closes.
            let notified = self.notify.notified();
            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            if self.available.load(Ordering::Acquire) >= bytes {
                continue;
            }
            notified.await;
        }
    }
}

type OpenAckSender = oneshot::Sender<Result<u32, (u16, String)>>;

struct StreamState {
    open_ack: Mutex<Option<OpenAckSender>>,
    to_client_tx: mpsc::Sender<ClientInbound>,
    queued_to_client_bytes: AtomicUsize,
    max_queued_bytes: usize,
    c2h_credit: CreditGate,
    closed: AtomicBool,
}

impl StreamState {
    fn new(
        open_ack_tx: OpenAckSender,
        to_client_tx: mpsc::Sender<ClientInbound>,
        initial_window_bytes: usize,
    ) -> Self {
        Self {
            open_ack: Mutex::new(Some(open_ack_tx)),
            to_client_tx,
            queued_to_client_bytes: AtomicUsize::new(0),
            max_queued_bytes: initial_window_bytes.saturating_mul(2).max(256 * 1024),
            c2h_credit: CreditGate::new(0),
            closed: AtomicBool::new(false),
        }
    }

    fn mark_closed(&self) -> bool {
        let was_open = !self.closed.swap(true, Ordering::AcqRel);
        if was_open {
            self.c2h_credit.close();
        }
        was_open
    }
}

pub struct HostSession {
    pub session_id: u64,
    pub relay_host_id: String,
    pub host_name: String,
    pub max_clients: usize,
    pub stream_window_bytes: u32,
    outbound_tx: mpsc::Sender<HostOutbound>,
    next_stream_id: AtomicU32,
    streams: DashMap<u32, Arc<StreamState>>,
    closed: AtomicBool,
}

impl HostSession {
    fn new(
        session_id: u64,
        relay_host_id: String,
        host_name: String,
        max_clients: usize,
        stream_window_bytes: u32,
        outbound_tx: mpsc::Sender<HostOutbound>,
    ) -> Self {
        Self {
            session_id,
            relay_host_id,
            host_name,
            max_clients,
            stream_window_bytes,
            outbound_tx,
            next_stream_id: AtomicU32::new(1),
            streams: DashMap::new(),
            closed: AtomicBool::new(false),
        }
    }

    fn allocate_stream_id(&self) -> u32 {
        loop {
            let id = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
            if id != 0 && !self.streams.contains_key(&id) {
                return id;
            }
        }
    }

    pub async fn send_frame(&self, frame: TunnelFrame) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        self.outbound_tx.send(HostOutbound::Frame(frame)).await.is_ok()
    }

    pub fn try_close_host(&self, code: u16, reason: &str) {
        self.closed.store(true, Ordering::Release);
        let _ = self.outbound_tx.try_send(HostOutbound::Close {
            code,
            reason: reason.to_string(),
        });
    }

    pub async fn handle_open_ack(&self, stream_id: u32, initial_credit: Option<u32>) {
        if let Some(stream) = self.streams.get(&stream_id).map(|e| e.value().clone()) {
            let credit = initial_credit
                .unwrap_or(self.stream_window_bytes)
                .clamp(64 * 1024, 16 * 1024 * 1024);
            stream.c2h_credit.grant(credit as usize);
            let tx = stream.open_ack.lock().await.take();
            if let Some(tx) = tx {
                let _ = tx.send(Ok(credit));
            }
        }
    }

    pub async fn handle_host_data(&self, stream_id: u32, payload: Vec<u8>) {
        let Some(stream) = self.streams.get(&stream_id).map(|e| e.value().clone()) else {
            return;
        };
        if stream.closed.load(Ordering::Acquire) {
            return;
        }
        let len = payload.len();
        let prev = stream.queued_to_client_bytes.fetch_add(len, Ordering::AcqRel);
        if prev.saturating_add(len) > stream.max_queued_bytes {
            stream.queued_to_client_bytes.fetch_sub(len, Ordering::AcqRel);
            self.close_stream_from_relay(
                stream_id,
                close_code::BACKPRESSURE_EXCEEDED,
                "client stream backpressure exceeded",
            )
            .await;
            return;
        }
        match stream.to_client_tx.try_send(ClientInbound::Data(payload)) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Full(_)) => {
                stream.queued_to_client_bytes.fetch_sub(len, Ordering::AcqRel);
                self.close_stream_from_relay(
                    stream_id,
                    close_code::BACKPRESSURE_EXCEEDED,
                    "client stream queue full",
                )
                .await;
            }
            Err(mpsc::error::TrySendError::Closed(_)) => {
                stream.queued_to_client_bytes.fetch_sub(len, Ordering::AcqRel);
                self.streams.remove(&stream_id);
            }
        }
    }

    pub fn handle_host_credit(&self, stream_id: u32, bytes: u32) {
        if let Some(stream) = self.streams.get(&stream_id) {
            stream.c2h_credit.grant(bytes as usize);
        }
    }

    pub async fn handle_host_close(&self, stream_id: u32, code: u16, reason: String) {
        if let Some((_, stream)) = self.streams.remove(&stream_id) {
            stream.mark_closed();
            if let Some(tx) = stream.open_ack.lock().await.take() {
                let _ = tx.send(Err((code, reason.clone())));
            }
            let _ = stream.to_client_tx.try_send(ClientInbound::Close { code, reason });
        }
    }

    pub async fn close_stream_from_client(&self, stream_id: u32, code: u16, reason: &str) {
        if let Some((_, stream)) = self.streams.remove(&stream_id)
            && stream.mark_closed()
        {
            if let Some(tx) = stream.open_ack.lock().await.take() {
                let _ = tx.send(Err((code, reason.to_string())));
            }
            let _ = self.send_frame(TunnelFrame::close(stream_id, code, reason)).await;
        }
    }

    async fn close_stream_from_relay(&self, stream_id: u32, code: u16, reason: &str) {
        if let Some((_, stream)) = self.streams.remove(&stream_id)
            && stream.mark_closed()
        {
            if let Some(tx) = stream.open_ack.lock().await.take() {
                let _ = tx.send(Err((code, reason.to_string())));
            }
            let _ = stream.to_client_tx.try_send(ClientInbound::Close {
                code,
                reason: reason.to_string(),
            });
            let _ = self.send_frame(TunnelFrame::close(stream_id, code, reason)).await;
        }
    }

    pub async fn close_all_streams(&self, code: u16, reason: &str) {
        self.closed.store(true, Ordering::Release);
        let keys: Vec<u32> = self.streams.iter().map(|e| *e.key()).collect();
        for stream_id in keys {
            if let Some((_, stream)) = self.streams.remove(&stream_id) {
                stream.mark_closed();
                if let Some(tx) = stream.open_ack.lock().await.take() {
                    let _ = tx.send(Err((code, reason.to_string())));
                }
                let _ = stream.to_client_tx.try_send(ClientInbound::Close {
                    code,
                    reason: reason.to_string(),
                });
            }
        }
    }

    pub fn active_stream_count(&self) -> usize {
        self.streams.len()
    }
}

/// Handle returned to an accepted client WebSocket task for bidirectional relay forwarding.
pub struct ActiveClientStream {
    pub stream_id: u32,
    pub host: Arc<HostSession>,
    stream: Arc<StreamState>,
    pub inbound_rx: mpsc::Receiver<ClientInbound>,
}

impl ActiveClientStream {
    /// Sends an opaque client binary frame to the Host, waiting for per-stream flow control credit.
    pub async fn send_to_host(&self, payload: Vec<u8>) -> bool {
        if !self.stream.c2h_credit.acquire(payload.len()).await {
            return false;
        }
        self.host.send_frame(TunnelFrame::data(self.stream_id, payload)).await
    }

    /// Marks bytes as flushed to the client socket, releasing queued-byte accounting.
    pub fn release_queued_bytes(&self, len: usize) {
        self.stream.queued_to_client_bytes.fetch_sub(len, Ordering::AcqRel);
    }

    /// Sends a batched CREDIT update to the Host so it can keep streaming.
    pub async fn grant_host_credit(&self, bytes: u32) -> bool {
        if bytes == 0 {
            return true;
        }
        self.host.send_frame(TunnelFrame::credit(self.stream_id, bytes)).await
    }

    pub async fn close(self, code: u16, reason: &str) {
        self.host.close_stream_from_client(self.stream_id, code, reason).await;
    }
}

pub struct RelayHub {
    config: RelayConfig,
    next_session_id: AtomicU64,
    hosts: DashMap<String, Arc<HostSession>>,
}

impl RelayHub {
    pub fn new(config: RelayConfig) -> Self {
        Self {
            config,
            next_session_id: AtomicU64::new(1),
            hosts: DashMap::new(),
        }
    }

    pub fn config(&self) -> &RelayConfig {
        &self.config
    }

    pub fn online_host_count(&self) -> usize {
        self.hosts.len()
    }

    pub fn is_host_online(&self, relay_host_id: &str) -> bool {
        self.hosts.contains_key(relay_host_id)
    }

    pub async fn register_host(
        &self,
        relay_host_id: String,
        host_name: String,
        requested_max_streams: Option<usize>,
    ) -> Result<(Arc<HostSession>, mpsc::Receiver<HostOutbound>), &'static str> {
        // Allow replacing an existing host even when at capacity.
        if !self.hosts.contains_key(&relay_host_id) && self.hosts.len() >= self.config.max_hosts {
            return Err("max_hosts_reached");
        }

        let session_id = self.next_session_id.fetch_add(1, Ordering::Relaxed);
        let max_clients = requested_max_streams
            .map(|n| n.clamp(1, self.config.max_clients_per_host))
            .unwrap_or(self.config.max_clients_per_host);
        let (outbound_tx, outbound_rx) = mpsc::channel(512);
        let session = Arc::new(HostSession::new(
            session_id,
            relay_host_id.clone(),
            host_name,
            max_clients,
            self.config.stream_window_bytes,
            outbound_tx,
        ));

        let previous = self.hosts.insert(relay_host_id, session.clone());
        if let Some(old) = previous {
            old.try_close_host(close_code::SUPERSEDED, "superseded");
            old.close_all_streams(close_code::SUPERSEDED, "host reconnected").await;
        }
        Ok((session, outbound_rx))
    }

    pub async fn unregister_host(&self, relay_host_id: &str, session_id: u64) {
        let removed = self
            .hosts
            .remove_if(relay_host_id, |_, s| s.session_id == session_id)
            .map(|(_, s)| s);
        if let Some(session) = removed {
            session.close_all_streams(close_code::HOST_OFFLINE, "host disconnected").await;
        }
    }

    pub async fn open_client_stream(
        &self,
        relay_host_id: &str,
        mode: &str,
        timeout: Duration,
    ) -> Result<ActiveClientStream, OpenStreamError> {
        let Some(host) = self.hosts.get(relay_host_id).map(|e| e.value().clone()) else {
            return Err(OpenStreamError::HostOffline);
        };
        if host.closed.load(Ordering::Acquire) {
            return Err(OpenStreamError::HostOffline);
        }
        if host.active_stream_count() >= host.max_clients {
            return Err(OpenStreamError::TooManyStreams);
        }

        let stream_id = host.allocate_stream_id();
        let (open_ack_tx, open_ack_rx) = oneshot::channel();
        let (to_client_tx, inbound_rx) = mpsc::channel(256);
        let stream = Arc::new(StreamState::new(
            open_ack_tx,
            to_client_tx,
            host.stream_window_bytes as usize,
        ));
        host.streams.insert(stream_id, stream.clone());

        if !host.send_frame(TunnelFrame::open(stream_id, mode)).await {
            host.streams.remove(&stream_id);
            return Err(OpenStreamError::TunnelClosed);
        }

        match tokio::time::timeout(timeout, open_ack_rx).await {
            Ok(Ok(Ok(_initial_credit))) => Ok(ActiveClientStream {
                stream_id,
                host,
                stream,
                inbound_rx,
            }),
            Ok(Ok(Err((code, reason)))) => {
                host.streams.remove(&stream_id);
                Err(OpenStreamError::Rejected { code, reason })
            }
            Ok(Err(_)) => {
                host.streams.remove(&stream_id);
                Err(OpenStreamError::TunnelClosed)
            }
            Err(_) => {
                host.close_stream_from_client(stream_id, close_code::OPEN_TIMEOUT, "open timeout")
                    .await;
                Err(OpenStreamError::OpenTimeout)
            }
        }
    }
}
