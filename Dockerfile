# Miisiij: one container holding the relay server, the LiveKit call server
# and a small reverse proxy. Built from the repository root.

# ---- the server, and the engine compiled for browsers
FROM rust:1-bookworm AS rust
WORKDIR /src
RUN rustup target add wasm32-unknown-unknown
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
RUN cargo build --release --locked -p miisiij-server -p miisiij-demo
RUN RUSTFLAGS='--cfg getrandom_backend="wasm_js"' cargo build --release --locked -p miisiij-wasm --target wasm32-unknown-unknown
RUN cargo install wasm-bindgen-cli --locked --version "$(grep -A1 '^name = "wasm-bindgen"$' Cargo.lock | grep version | head -1 | sed -E 's/.*"(.*)"/\1/')"
RUN wasm-bindgen --target web --out-dir /pkg target/wasm32-unknown-unknown/release/miisiij_wasm.wasm

# ---- the web client
FROM node:22-bookworm AS web
WORKDIR /web
COPY clients/web/package.json clients/web/package-lock.json ./
RUN npm ci
COPY clients/web ./
COPY --from=rust /pkg ./src/core/pkg
RUN npm run build

FROM livekit/livekit-server:v1.13.11 AS livekit
FROM caddy:2 AS caddy

# ---- runtime
FROM debian:bookworm-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates tini sqlite3 \
 && rm -rf /var/lib/apt/lists/*
COPY --from=rust /src/target/release/miisiij-server /src/target/release/miisiij-demo /usr/local/bin/
COPY --from=livekit /livekit-server /usr/local/bin/livekit-server
COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY --from=web /web/dist /app/web
COPY deploy/entrypoint.sh deploy/Caddyfile /app/
RUN chmod +x /app/entrypoint.sh
# 8080: HTTPS traffic from the platform's router (API, web app, call signalling)
# 7882/udp: call media. 7881/tcp: call media when a network blocks UDP.
EXPOSE 8080 7881 7882/udp
ENTRYPOINT ["/usr/bin/tini", "--", "/app/entrypoint.sh"]
