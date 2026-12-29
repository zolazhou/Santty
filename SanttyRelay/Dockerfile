# syntax=docker/dockerfile:1
FROM rust:1-alpine AS builder
RUN apk add --no-cache musl-dev
WORKDIR /app
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
COPY SanttyCLI/Cargo.toml ./SanttyCLI/
COPY SanttyCLI/src ./SanttyCLI/src
COPY SanttyDaemon/Cargo.toml ./SanttyDaemon/
COPY SanttyDaemon/src ./SanttyDaemon/src
COPY SanttyRelay/Cargo.toml ./SanttyRelay/
COPY SanttyRelay/src ./SanttyRelay/src
RUN --mount=type=cache,id=santty-relay-cargo-registry,target=/usr/local/cargo/registry \
    --mount=type=cache,id=santty-relay-cargo-target,target=/app/target \
    cargo build --locked --release -p santty-relay && cp target/release/santty-relay /santty-relay

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=builder /santty-relay /santty-relay
USER 65532:65532
ENV SANTTY_RELAY_LISTEN=0.0.0.0:8080
EXPOSE 8080
ENTRYPOINT ["/santty-relay"]
