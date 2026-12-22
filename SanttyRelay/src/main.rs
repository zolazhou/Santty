use std::net::SocketAddr;

use clap::Parser;
use tracing::{info, warn};
use tracing_subscriber::EnvFilter;

use santty_relay::config::RelayConfig;
use santty_relay::server::build_router;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("santty_relay=info,warn")),
        )
        .init();

    // Intentionally select `ring` so static musl / Alpine Docker builds avoid aws-lc cmake/C++ toolchains.
    #[allow(deprecated)]
    let _ = rustls::crypto::ring::default_provider().install_default();

    let config = RelayConfig::parse().normalized();
    if config.host_tokens.is_empty() && config.host_allowlist.is_empty() {
        warn!("SANTTY_RELAY_TOKEN and SANTTY_RELAY_HOST_ALLOWLIST are both empty; relay accepts any host!");
    }

    let listen_addr = config.listen;
    let tls_cert = config.tls_cert.clone();
    let tls_key = config.tls_key.clone();

    let (router, _hub) = build_router(config);

    match (tls_cert, tls_key) {
        (Some(cert_path), Some(key_path)) => {
            let tls_config = axum_server::tls_rustls::RustlsConfig::from_pem_file(&cert_path, &key_path).await?;
            info!(%listen_addr, cert = %cert_path.display(), "santty-relay listening with built-in TLS");
            let handle = axum_server::Handle::new();
            let shutdown_handle = handle.clone();
            tokio::spawn(async move {
                shutdown_signal().await;
                info!("shutting down santty-relay");
                shutdown_handle.graceful_shutdown(Some(std::time::Duration::from_secs(5)));
            });
            axum_server::bind_rustls(listen_addr, tls_config)
                .handle(handle)
                .serve(router.into_make_service_with_connect_info::<SocketAddr>())
                .await?;
        }
        (None, None) => {
            let listener = tokio::net::TcpListener::bind(listen_addr).await?;
            info!(%listen_addr, "santty-relay listening (HTTP/WS; place behind Caddy/Nginx TLS in production)");
            axum::serve(
                listener,
                router.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .with_graceful_shutdown(shutdown_signal())
            .await?;
        }
        _ => {
            return Err("Both --tls-cert and --tls-key must be provided together".into());
        }
    }

    Ok(())
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        if let Ok(mut sig) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            sig.recv().await;
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
}
