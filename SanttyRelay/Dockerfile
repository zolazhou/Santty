# syntax=docker/dockerfile:1

FROM rust:1-alpine AS builder
RUN apk add --no-cache musl-dev
WORKDIR /app

COPY Cargo.toml Cargo.lock* ./
RUN --mount=type=cache,id=santty-relay-cargo-registry,target=/usr/local/cargo/registry \
    --mount=type=cache,id=santty-relay-cargo-git,target=/usr/local/cargo/git \
    mkdir -p src && echo 'fn main() {}' > src/main.rs && cargo build --release && rm -rf src

COPY src ./src
RUN --mount=type=cache,id=santty-relay-cargo-registry,target=/usr/local/cargo/registry \
    --mount=type=cache,id=santty-relay-cargo-git,target=/usr/local/cargo/git \
    touch src/main.rs && cargo build --release

FROM scratch
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/
COPY --from=builder /app/target/release/santty-relay /santty-relay

USER 65532:65532
ENV SANTTY_RELAY_LISTEN=0.0.0.0:8080
EXPOSE 8080

ENTRYPOINT ["/santty-relay"]
