# opencode-notify-relay-stream

A small self-hosted relay for OpenCode notifications that keeps the `v2` end-to-end
encrypted push format and replaces the official FCM/APNs last mile with a WebSocket
connection from the Android app. The phone does not need Google Play services.

The Android app is built with:

```sh
OPENCODE_NOTIFY_RELAY_URL=https://notify.example.com/notify-relay \
OPENCODE_NOTIFY_RELAY_TRANSPORT=stream \
./gradlew :app:assembleRelease
```

`OPENCODE_NOTIFY_RELAY_URL` may be an origin or an origin with a path prefix. The build
defaults to the official relay and the old FCM transport, so existing builds are unchanged.

## Protocol

All routes are relative to the configured prefix (`/notify-relay` by default):

- `POST /notify-relay/v2/register` — the app sends `{ token, environment: "stream", ref }`
  and gets `{ callbackURL, expiresAt }`. The callback URL carries an AES-256-GCM sealed
  capability (`SEAL_KEY`) valid for 30 days.
- `POST /notify-relay/v2/notify/<sealed>` — OpenCode POSTs `{ box }`, `{ box, silent }` or
  `{}`. The relay unseals the capability, sends `{ type: "push", ref, box, silent, mid }`
  to the phone, and waits up to 1.5 seconds for `{ type: "ack", mid }`. If the phone is
  offline or does not acknowledge, the message is queued for up to 24 hours.
- `WebSocket /notify-relay/v2/stream` — the app authenticates with
  `{ "type": "auth", "token": "<stream token>" }`, receives `{ "type": "ready" }`, then
  receives push messages and acknowledges each one. The server sends WebSocket pings and
  drops idle connections after 60 seconds.
- `GET /notify-relay/health` — returns connection and queue counts.

The relay never sees the phone's private key and cannot open `box`. It does see the
stream token, `ref`, delivery metadata and connection timing. Tokens and box payloads are
never logged.

## Run

`server.mjs` needs Node.js 22+ and has no npm dependencies.

```sh
PORT=8787 HOST=127.0.0.1 \
PUBLIC_ORIGIN=https://notify.example.com/notify-relay \
SEAL_KEY="$(openssl rand -base64 32)" \
STATE_FILE=/var/lib/notify-relay/queue.json \
node server.mjs
```

See `opencode-notify-stream.service` for a systemd unit. Put the environment in
`/etc/notify-relay/env` (mode 0600) and proxy the prefix to `127.0.0.1:8787` with nginx
(including WebSocket upgrade headers and a long `proxy_read_timeout`).

Run the smoke test with `node test.mjs` (it starts its own server on port 18787 with a
temporary queue file).
