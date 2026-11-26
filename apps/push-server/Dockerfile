# Multi-stage build for pebble-push-server (APNs + FCM zero-content relay)
FROM rust:1.86-alpine AS builder
RUN apk add --no-cache musl-dev pkgconfig
WORKDIR /app

COPY Cargo.toml Cargo.lock ./
COPY crates/ crates/
COPY apps/push-server/ apps/push-server/
COPY src-tauri/Cargo.toml src-tauri/Cargo.toml
RUN mkdir -p src-tauri/src && echo "pub fn run() {}" > src-tauri/src/lib.rs

RUN cargo build --release -p pebble-push-server

FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata
COPY --from=builder /app/target/release/pebble-push-server /usr/local/bin/pebble-push-server
VOLUME /data
EXPOSE 8787
ENV PUSH_BIND_ADDR=0.0.0.0:8787
ENV PUSH_DB_PATH=/data/push-server.db
CMD ["pebble-push-server"]
