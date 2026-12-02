# MotoMirror relay

A small WebSocket relay that lets the Mac and the phone reach each other
when they are not on the same network and Tailscale is not available.
Both sides dial **out** to the relay; neither side accepts inbound
connections, so no ports are opened anywhere. It works on mobile data,
restricted Wi-Fi, and different networks.

Wire contract: `docs/COMPANION-PROTOCOL.md` §2.8
(`motomirror-companion/1`). The relay is transport only: once paired,
the phone and the Mac speak the companion protocol exactly as on a
direct WebSocket.

## How it works

- WebSocket endpoint: `wss://<relay-host>/mirror`
- Health endpoint: `GET /health` → `{"status":"ok"}`
- The first text frame from each client **must** be:
  ```json
  {"type":"relay_hello","role":"phone"|"mac","token":"<pairing token>"}
  ```
  The relay never forwards `relay_hello`.
- Pairing: the relay computes `SHA-256(token)` as the pairing key and
  never stores or logs the raw token. When a phone and a Mac with the
  same key are both connected, it bridges them — every subsequent frame
  (text or binary) is forwarded unchanged in both directions.
- Only one pair per token at a time; a new connection for the same
  role + token replaces the old one (the old one is closed).
- A connection unpaired after 60 s is closed.
- Max frame sizes are the protocol §1 limits: 64 KiB text, 4 MiB binary.
  Oversize frames close the connection.
- The relay does not parse, store, or log frame contents. It logs only
  connect / disconnect / pair events, with a truncated key hash
  (first 8 hex chars).

## Why Go

- A single static binary with no runtime dependencies: the Docker image
  is a ~10 MB `scratch` image (`Dockerfile`, multi-stage build).
- Tiny memory footprint and no interpreter to keep alive — ideal for a
  long-running server on the Mac mini (OrbStack/Docker).
- `net/http` plus one well-maintained WebSocket library is all it needs;
  the whole server is one small, readable `main.go` (~300 lines).

### Dependency

- `nhooyr.io/websocket` **v1.8.17** — the latest release in the 1.8.x
  line, confirmed to exist on the Go module proxy
  (`proxy.golang.org/nhooyr.io/websocket/@v/list`, released 2024-08-10).
- Note: that import path is now deprecated upstream — Coder maintains
  the same library at `github.com/coder/websocket` (the API is
  identical). v1.8.17 is pinned deliberately because the task specified
  the `nhooyr.io/websocket` 1.8.x line; switching to
  `github.com/coder/websocket` later is a one-line import-path change
  plus `go mod tidy`, and is the right move if the relay ever needs a
  fix from upstream.
- Go 1.23 (see `go.mod`). The binary builds with any Go ≥ 1.23.

## Run locally

```sh
cd relay
go run .                 # listens on :8080
PORT=9090 go run .       # custom port
curl localhost:8080/health   # {"status":"ok"}
```

Config is env-only: `PORT` (default `8080`). No secrets in the relay's
config — the pairing token arrives per-connection from the clients and
is never written to disk or config.

Or with Docker:

```sh
cd relay
docker build -t motomirror-relay .
docker run --rm -p 127.0.0.1:8081:8080 motomirror-relay
```

## Run on the Mac mini

From this directory on the mini:

```sh
cp .env.example .env   # then paste the tunnel token into .env
docker compose up -d
docker compose logs -f relay
```

`docker-compose.yml` runs two containers (same pattern as the
browser-tunnel pack):

- `relay` — this server, port bound localhost-only (`127.0.0.1:8081:8080`).
- `cloudflared` — a Cloudflare Tunnel that exposes the relay to the
  internet without opening any router ports.

## Cloudflare side (summary)

The full user-facing steps live in `docs/SETUP-COMPANION.md`. In brief:

1. In the Cloudflare dashboard (Zero Trust), create a tunnel and copy
   its token into the mini's `.env` as `TUNNEL_TOKEN`.
2. Give the tunnel a public hostname (e.g. `mirror.inkwork.studio`)
   routing to `http://relay:8080`.
3. Add a Cloudflare Access application for that hostname allowing only
   the user's email. **Do not expose the relay port publicly without
   Access in front of it.**
4. Point the Mac and the phone at the relay URL (`wss://…/mirror`):
   Mac reads `~/.config/motomirror/relay.json` or `MOTOMIRROR_RELAY_URL`;
   Android reads `android/relay.properties`. Absent on a side = relay
   disabled on that side.

## Trust model (honest)

- The relay **sees the pairing token** (it must, to pair) and **can see
  and modify the frames it forwards** — the companion protocol has no
  end-to-end encryption in v1. Anyone who controls the relay (or the
  machine it runs on) could observe or tamper with the mirror session.
- That is acceptable for v1 because the relay runs on the user's own
  server (the Mac mini at home) and is reached only via Cloudflare
  Tunnel + Cloudflare Access (only the user's email). Exposure is
  limited to the user's own infrastructure.
- Do not run this relay on a server you do not control, and do not
  expose it publicly without Access in front of it. End-to-end
  encryption is future work (protocol §5).

## Tests

```sh
cd relay
go test ./...   # unit tests for pairing + in-process bridge tests over
                # real WebSockets (httptest, localhost only — no network)
```

The tests cover: pairing-key hashing, hub register/replace/remove,
text + binary forwarding both ways, `relay_hello` never being
forwarded, pair teardown on disconnect, replacement closing the old
connection, bad hello / bad role closing the connection, oversize text
frames closing the connection, the 60 s unpaired timeout (shortened
in-test), and `/health`.
