//! Inner frames of a dedicated, authenticated port session. The relay sees only ciphertext.
use crate::{FrameKind, TunnelFrame};
use anyhow::{Context, Result, bail, ensure};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    sync::{Semaphore, mpsc},
    task::{AbortHandle, JoinSet},
    time::timeout,
};

const CHUNK: usize = 32 * 1024;
const WINDOW: usize = 8;
const MAX_CHANNELS: usize = 64;

struct Channel {
    input: mpsc::Sender<Vec<u8>>,
    credit: Arc<Semaphore>,
    task: AbortHandle,
}

pub struct Ports {
    last: u32,
    channels: HashMap<u32, Channel>,
    tasks: JoinSet<(u32, Result<()>)>,
    tx: mpsc::Sender<TunnelFrame>,
    rx: mpsc::Receiver<TunnelFrame>,
}

impl Default for Ports {
    fn default() -> Self {
        let (tx, rx) = mpsc::channel(32);
        Self {
            last: 0,
            channels: HashMap::new(),
            tasks: JoinSet::new(),
            tx,
            rx,
        }
    }
}

impl Ports {
    pub fn accept(&mut self, socket: TcpStream, port: u16) -> Result<Option<TunnelFrame>> {
        if self.channels.len() >= MAX_CHANNELS {
            return Ok(None);
        }
        let id = self.last.checked_add(1).context("Channel IDs exhausted")?;
        self.start(id, port, Some(socket));
        Ok(Some(TunnelFrame {
            stream_id: id,
            kind: FrameKind::Open,
            payload: port.to_le_bytes().to_vec(),
        }))
    }

    fn start(&mut self, id: u32, port: u16, local: Option<TcpStream>) {
        self.last = id;
        let (input, rx) = mpsc::channel(WINDOW);
        let credit = Arc::new(Semaphore::new(WINDOW));
        let permits = credit.clone();
        let tx = self.tx.clone();
        let task = self
            .tasks
            .spawn(async move { (id, pump(id, port, local, rx, permits, tx).await) });
        self.channels.insert(
            id,
            Channel {
                input,
                credit,
                task,
            },
        );
    }

    // Only the host receives a nonempty list, scoped to the authenticated device.
    pub fn receive(&mut self, bytes: &[u8], allowed: &[u16]) -> Result<Option<TunnelFrame>> {
        let frame = TunnelFrame::decode(bytes, CHUNK as u32)?;
        let id = frame.stream_id;
        if id == 0 {
            ensure!(frame.payload.is_empty(), "Invalid heartbeat");
            return match frame.kind {
                FrameKind::Ping if !allowed.is_empty() => Ok(Some(TunnelFrame::pong(Vec::new()))),
                FrameKind::Pong if allowed.is_empty() => Ok(None),
                _ => bail!("Invalid port session control frame"),
            };
        }
        if frame.kind == FrameKind::Open {
            let port = u16::from_le_bytes(
                frame
                    .payload
                    .try_into()
                    .map_err(|_| anyhow::anyhow!("Invalid port"))?,
            );
            ensure!(
                id > self.last && port != 0 && allowed.contains(&port),
                "Unauthorized channel"
            );
            if self.channels.len() >= MAX_CHANNELS {
                self.last = id;
                return Ok(Some(TunnelFrame::close(id, 1, "busy")));
            }
            self.start(id, port, None);
            return Ok(None);
        }
        // Late data or credit may cross a reset. IDs are never reused.
        let Some(ch) = self.channels.get(&id) else {
            return Ok(None);
        };
        match frame.kind {
            FrameKind::Data => {
                if ch.input.try_send(frame.payload).is_err() {
                    self.channels.remove(&id).unwrap().task.abort();
                    return Ok(Some(TunnelFrame::close(id, 1, "closed")));
                }
            }
            FrameKind::Credit if frame.payload == 1u32.to_le_bytes() => {
                ensure!(ch.credit.available_permits() < WINDOW, "Invalid credit");
                ch.credit.add_permits(1);
            }
            FrameKind::Close => self.channels.remove(&id).unwrap().task.abort(),
            _ => bail!("Invalid port frame"),
        }
        Ok(None)
    }

    pub async fn next_frame(&mut self) -> Result<TunnelFrame> {
        loop {
            tokio::select! {
                Some(frame) = self.rx.recv() => return Ok(frame),
                Some(done) = self.tasks.join_next() => {
                    if matches!(&done, Err(e) if e.is_cancelled()) { continue }
                    let (id, result) = done?;
                    self.channels.remove(&id);
                    if result.is_err() {
                        return Ok(TunnelFrame::close(id, 1, "TCP connection failed"));
                    }
                }
            }
        }
    }
}

async fn pump(
    id: u32,
    port: u16,
    local: Option<TcpStream>,
    mut rx: mpsc::Receiver<Vec<u8>>,
    credit: Arc<Semaphore>,
    tx: mpsc::Sender<TunnelFrame>,
) -> Result<()> {
    let mut socket = match local {
        Some(s) => s,
        None => {
            timeout(Duration::from_secs(5), async {
                match TcpStream::connect(("127.0.0.1", port)).await {
                    Ok(s) => Ok(s),
                    Err(_) => TcpStream::connect(("::1", port)).await,
                }
            })
            .await??
        }
    };
    socket.set_nodelay(true)?;
    let (mut read, mut write) = socket.split();
    let send = async {
        let mut buf = vec![0; CHUNK];
        loop {
            credit.acquire().await?.forget();
            let n = read.read(&mut buf).await?;
            tx.send(TunnelFrame::data(id, buf[..n].to_vec())).await?;
            if n == 0 {
                return Ok::<_, anyhow::Error>(());
            }
        }
    };
    let receive = async {
        while let Some(data) = rx.recv().await {
            // Empty data is a half-close: keep reading the response in the other direction.
            if data.is_empty() {
                write.shutdown().await?;
                return Ok::<_, anyhow::Error>(());
            }
            write.write_all(&data).await?;
            tx.send(TunnelFrame::credit(id, 1)).await?;
        }
        bail!("Port session ended")
    };
    tokio::try_join!(send, receive)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn open_is_limited_to_negotiated_ports_on_the_host() {
        let mut mux = Ports::default();
        let mut open = TunnelFrame::open(1, "");
        open.payload = 5173u16.to_le_bytes().to_vec();
        assert!(mux.receive(&open.encode(), &[]).is_err());
        assert!(mux.receive(&open.encode(), &[3000]).is_err());
        open.payload.push(0);
        assert!(mux.receive(&open.encode(), &[5173]).is_err());
        open.payload = vec![0, 0];
        assert!(mux.receive(&open.encode(), &[0]).is_err());
    }
}
