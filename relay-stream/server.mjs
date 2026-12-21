import http from "node:http"
import crypto from "node:crypto"
import fs from "node:fs"
import path from "node:path"

const PORT = Number(process.env.PORT || 8787)
const HOST = process.env.HOST || "127.0.0.1"
const BASE = "/notify-relay"
const PUBLIC_ORIGIN = (process.env.PUBLIC_ORIGIN || "http://127.0.0.1:8787/notify-relay").replace(/\/+$/, "")
const SEAL_KEY = Buffer.from(process.env.SEAL_KEY || "", "base64")
const STATE_FILE = process.env.STATE_FILE || "/var/lib/notify-relay/queue.json"
const TTL_SECONDS = 30 * 24 * 60 * 60
const MESSAGE_TTL_MS = 24 * 60 * 60 * 1000
const MAX_BODY_BYTES = 8 * 1024
const MAX_BOX_BYTES = 2700
const MIN_BOX_BYTES = 29
const MAX_WS_MESSAGE_BYTES = 16 * 1024
const MAX_QUEUE_PER_TOKEN = 100
const MAX_QUEUE_TOTAL = 2000
const AUTH_TIMEOUT_MS = 10_000
const ACK_TIMEOUT_MS = 1_500
const IDLE_TIMEOUT_MS = 60_000
const PING_INTERVAL_MS = 20_000
const SEAL_AAD = Buffer.from("opencode-notify-route-v2")
const TOKEN_PATTERN = /^[A-Za-z0-9_-]{32,128}$/
const REF_PATTERN = /^[A-Za-z0-9-]{1,64}$/
const CANONICAL_BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/

if (SEAL_KEY.length !== 32) {
  console.error("SEAL_KEY must be base64 of 32 bytes")
  process.exit(1)
}

const queue = new Map()
let saveTimer = null

function loadQueue() {
  try {
    const raw = JSON.parse(fs.readFileSync(STATE_FILE, "utf8"))
    if (!raw || raw.version !== 1 || !Array.isArray(raw.entries)) return
    const now = Date.now()
    for (const entry of raw.entries) {
      if (!Array.isArray(entry) || entry.length !== 2) continue
      const [token, items] = entry
      if (!TOKEN_PATTERN.test(token) || !Array.isArray(items)) continue
      const kept = items
        .filter(
          (item) =>
            item && typeof item.mid === "string" && typeof item.expiresAt === "number" && item.expiresAt > now &&
            item.message && typeof item.message === "object",
        )
        .slice(-MAX_QUEUE_PER_TOKEN)
      if (kept.length > 0) queue.set(token, kept)
    }
  } catch (error) {
    if (error?.code !== "ENOENT") console.error("queue state not loaded:", error?.message || "error")
  }
}

function saveQueueNow() {
  if (saveTimer) {
    clearTimeout(saveTimer)
    saveTimer = null
  }
  try {
    fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true, mode: 0o700 })
    const entries = Array.from(queue.entries())
    const temp = `${STATE_FILE}.tmp`
    fs.writeFileSync(temp, JSON.stringify({ version: 1, entries }), { mode: 0o600 })
    fs.renameSync(temp, STATE_FILE)
  } catch (error) {
    console.error("queue state not saved:", error?.message || "error")
  }
}

function saveQueue() {
  if (saveTimer) return
  saveTimer = setTimeout(saveQueueNow, 100)
  saveTimer.unref?.()
}

function totalQueued() {
  let count = 0
  for (const items of queue.values()) count += items.length
  return count
}

function pruneQueue() {
  const now = Date.now()
  let changed = false
  for (const [token, items] of queue) {
    const kept = items.filter((item) => item.expiresAt > now)
    if (kept.length === 0) {
      queue.delete(token)
      changed = true
    } else if (kept.length !== items.length) {
      queue.set(token, kept)
      changed = true
    }
  }
  while (totalQueued() > MAX_QUEUE_TOTAL) {
    const oldest = queue.keys().next().value
    if (oldest === undefined) break
    queue.delete(oldest)
    changed = true
  }
  if (changed) saveQueue()
}

function enqueue(token, item) {
  const now = Date.now()
  const items = queue.get(token) || []
  if (!items.some((existing) => existing.mid === item.mid)) {
    items.push({ mid: item.mid, message: item.message, expiresAt: now + MESSAGE_TTL_MS })
  }
  while (items.length > MAX_QUEUE_PER_TOKEN) items.shift()
  queue.set(token, items)
  pruneQueue()
  saveQueue()
}

function removeQueued(mid, token) {
  const items = queue.get(token)
  if (!items) return
  const kept = items.filter((item) => item.mid !== mid)
  if (kept.length === items.length) return
  if (kept.length === 0) queue.delete(token)
  else queue.set(token, kept)
  saveQueue()
}

function waitForAck(token, mid, send) {
  return new Promise((resolve) => {
    let settled = false
    const finish = (acked) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      waiters.delete(mid)
      resolve(acked)
    }
    const timer = setTimeout(() => finish(false), ACK_TIMEOUT_MS)
    waiters.set(mid, { token, finish })
    if (!send()) finish(false)
  })
}

function onAck(token, mid) {
  const waiter = waiters.get(mid)
  if (waiter && waiter.token === token) waiter.finish(true)
  removeQueued(mid, token)
}

function json(res, status, body) {
  const payload = JSON.stringify(body)
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(payload),
    "cache-control": "no-store",
  })
  res.end(payload)
}

function text(res, status, body) {
  res.writeHead(status, { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" })
  res.end(body)
}

function seal(token, ref, expires) {
  const iv = crypto.randomBytes(12)
  const cipher = crypto.createCipheriv("aes-256-gcm", SEAL_KEY, iv)
  cipher.setAAD(SEAL_AAD)
  const plaintext = Buffer.from(JSON.stringify({ v: 2, t: token, r: ref, x: expires }))
  const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final()])
  const tag = cipher.getAuthTag()
  return Buffer.concat([Buffer.from([0x03]), iv, ciphertext, tag]).toString("base64url")
}

function unseal(value) {
  if (typeof value !== "string" || value.length > 1024 || !/^[A-Za-z0-9_-]+$/.test(value)) return { ok: false, reason: "invalid" }
  const bytes = Buffer.from(value, "base64url")
  if (bytes.length <= 1 + 12 + 16 || bytes[0] !== 0x03) return { ok: false, reason: "invalid" }
  try {
    const iv = bytes.subarray(1, 13)
    const tag = bytes.subarray(bytes.length - 16)
    const ciphertext = bytes.subarray(13, bytes.length - 16)
    const decipher = crypto.createDecipheriv("aes-256-gcm", SEAL_KEY, iv)
    decipher.setAAD(SEAL_AAD)
    decipher.setAuthTag(tag)
    const plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString("utf8")
    const fields = JSON.parse(plaintext)
    if (
      !fields || fields.v !== 2 || typeof fields.t !== "string" || !TOKEN_PATTERN.test(fields.t) ||
      typeof fields.r !== "string" || !REF_PATTERN.test(fields.r) || !Number.isSafeInteger(fields.x)
    ) {
      return { ok: false, reason: "invalid" }
    }
    if (fields.x <= Math.floor(Date.now() / 1000)) return { ok: false, reason: "expired" }
    return { ok: true, token: fields.t, ref: fields.r }
  } catch {
    return { ok: false, reason: "invalid" }
  }
}

function readJsonBody(req, limit) {
  return new Promise((resolve, reject) => {
    const declared = Number(req.headers["content-length"])
    if (Number.isFinite(declared) && declared > limit) {
      const error = new Error("too_large")
      error.code = "TOO_LARGE"
      reject(error)
      req.resume()
      return
    }
    const chunks = []
    let size = 0
    let done = false
    req.on("data", (chunk) => {
      if (done) return
      size += chunk.length
      if (size > limit) {
        done = true
        const error = new Error("too_large")
        error.code = "TOO_LARGE"
        reject(error)
        req.resume()
        return
      }
      chunks.push(chunk)
    })
    req.on("end", () => {
      if (done) return
      try {
        const parsed = JSON.parse(Buffer.concat(chunks).toString("utf8"))
        if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
          const error = new Error("invalid")
          error.code = "INVALID"
          reject(error)
          return
        }
        resolve(parsed)
      } catch {
        const error = new Error("invalid")
        error.code = "INVALID"
        reject(error)
      }
    })
    req.on("error", (error) => {
      if (!done) reject(error)
    })
  })
}

function isBox(value) {
  if (typeof value !== "string" || value.length > Math.ceil(MAX_BOX_BYTES / 3) * 4 || !CANONICAL_BASE64.test(value)) {
    return false
  }
  const bytes = Buffer.from(value, "base64")
  if (bytes.length < MIN_BOX_BYTES || bytes.length > MAX_BOX_BYTES) return false
  return bytes.toString("base64") === value
}

function parseNotifyPayload(body, ref) {
  const keys = Object.keys(body)
  if (keys.length === 0) return { type: "push", ref, generic: true, silent: false }
  if (!isBox(body.box)) return undefined
  if (keys.length === 1) return { type: "push", ref, box: body.box, silent: false }
  if (keys.length === 2 && typeof body.silent === "boolean") {
    return { type: "push", ref, box: body.box, silent: body.silent }
  }
  return undefined
}

async function handleRegister(req, res) {
  const body = await readJsonBody(req, 1024)
  if (
    body.environment !== "stream" || typeof body.token !== "string" || !TOKEN_PATTERN.test(body.token) ||
    typeof body.ref !== "string" || !REF_PATTERN.test(body.ref)
  ) {
    return json(res, 400, { error: "invalid_request" })
  }
  const expires = Math.floor(Date.now() / 1000) + TTL_SECONDS
  const sealed = seal(body.token, body.ref, expires)
  return json(res, 200, {
    callbackURL: `${PUBLIC_ORIGIN}/v2/notify/${sealed}`,
    expiresAt: new Date(expires * 1000).toISOString(),
  })
}

async function handleNotify(req, res, sealed) {
  const unsealed = unseal(sealed)
  if (!unsealed.ok) {
    return unsealed.reason === "expired" ? json(res, 410, { status: "expired" }) : json(res, 404, { error: "not_found" })
  }
  const body = await readJsonBody(req, MAX_BODY_BYTES)
  const payload = parseNotifyPayload(body, unsealed.ref)
  if (!payload) return json(res, 400, { error: "invalid_request" })
  const mid = crypto.randomUUID()
  const message = { ...payload, mid }
  const item = { mid, message }
  const connection = connections.get(unsealed.token)
  if (connection && !connection.closed) {
    const acked = await waitForAck(unsealed.token, mid, () => connection.sendJson(message))
    if (acked) return json(res, 202, { status: "sent" })
  }
  enqueue(unsealed.token, item)
  return json(res, 202, { status: "queued" })
}

async function handleRequest(req, res) {
  const url = new URL(req.url || "/", "http://localhost")
  const pathname = url.pathname

  if ((pathname === BASE || pathname === `${BASE}/health`) && (req.method === "GET" || req.method === "HEAD")) {
    if (pathname === BASE) return text(res, 200, "ok\n")
    return json(res, 200, { ok: true, connections: connections.size, queued: totalQueued() })
  }
  if (pathname === `${BASE}/v2/register`) {
    if (req.method !== "POST") return json(res, 404, { error: "not_found" })
    return handleRegister(req, res)
  }
  const notifyMatch = new RegExp(`^${BASE}/v2/notify/([A-Za-z0-9_-]+)$`).exec(pathname)
  if (notifyMatch) {
    if (req.method !== "POST") return json(res, 404, { error: "not_found" })
    return handleNotify(req, res, notifyMatch[1])
  }
  return json(res, 404, { error: "not_found" })
}

// WebSocket connection handling. The client sends auth, push acknowledgements, pong and close.
const connections = new Map()
const waiters = new Map()

function sendFrame(conn, opcode, payload) {
  if (conn.socket.destroyed || !conn.socket.writable) return false
  const length = payload.length
  let header
  if (length < 126) {
    header = Buffer.from([0x80 | opcode, length])
  } else if (length < 65536) {
    header = Buffer.alloc(4)
    header[0] = 0x80 | opcode
    header[1] = 126
    header.writeUInt16BE(length, 2)
  } else {
    header = Buffer.alloc(10)
    header[0] = 0x80 | opcode
    header[1] = 127
    header.writeBigUInt64BE(BigInt(length), 2)
  }
  try {
    return conn.socket.write(Buffer.concat([header, payload]))
  } catch {
    return false
  }
}

function createConnection(socket) {
  const conn = {
    socket,
    token: null,
    authenticated: false,
    closed: false,
    buffer: Buffer.alloc(0),
    fragments: [],
    fragmentBytes: 0,
    fragmentOpcode: 0,
    lastActivity: Date.now(),
    authTimer: null,
  }

  conn.sendJson = (value) => sendFrame(conn, 0x1, Buffer.from(JSON.stringify(value), "utf8"))

  conn.close = (code = 1000, reason = "") => {
    if (conn.closed) return
    conn.closed = true
    if (conn.authTimer) clearTimeout(conn.authTimer)
    const reasonBytes = Buffer.from(reason, "utf8").subarray(0, 120)
    const payload = Buffer.alloc(2 + reasonBytes.length)
    payload.writeUInt16BE(code, 0)
    reasonBytes.copy(payload, 2)
    sendFrame(conn, 0x8, payload)
    try {
      socket.end()
    } catch {}
    if (conn.token && connections.get(conn.token) === conn) connections.delete(conn.token)
  }

  function onText(text) {
    let parsed
    try {
      parsed = JSON.parse(text)
    } catch {
      return
    }
    if (!parsed || typeof parsed !== "object") return
    if (parsed.type === "ack") {
      if (conn.authenticated && typeof parsed.mid === "string" && conn.token) onAck(conn.token, parsed.mid)
      return
    }
    if (parsed.type !== "auth") return
    if (conn.authenticated) return
    const token = parsed.token
    if (typeof token !== "string" || !TOKEN_PATTERN.test(token)) {
      conn.close(4003, "invalid token")
      return
    }
    conn.authenticated = true
    if (conn.authTimer) clearTimeout(conn.authTimer)
    const previous = connections.get(token)
    connections.set(token, conn)
    conn.token = token
    if (previous && previous !== conn) previous.close(4001, "replaced")
    conn.sendJson({ type: "ready" })
    flushQueue(token)
  }

  function handleFrame(fin, opcode, payload) {
    conn.lastActivity = Date.now()
    if (opcode === 0x8) {
      conn.close(1000)
      return
    }
    if (opcode === 0x9) {
      sendFrame(conn, 0xA, payload)
      return
    }
    if (opcode === 0xA) return
    if (opcode === 0x2) {
      conn.close(1003, "text only")
      return
    }
    if (opcode === 0x1 || opcode === 0x0) {
      if (opcode === 0x1 && conn.fragmentOpcode !== 0) {
        conn.close(1002, "protocol error")
        return
      }
      if (opcode === 0x0 && conn.fragmentOpcode === 0) {
        conn.close(1002, "protocol error")
        return
      }
      if (opcode === 0x1) conn.fragmentOpcode = 0x1
      conn.fragments.push(payload)
      conn.fragmentBytes += payload.length
      if (conn.fragmentBytes > MAX_WS_MESSAGE_BYTES) {
        conn.close(1009, "too large")
        return
      }
      if (!fin) return
      const full = Buffer.concat(conn.fragments).toString("utf8")
      conn.fragments = []
      conn.fragmentBytes = 0
      conn.fragmentOpcode = 0
      onText(full)
    }
  }

  conn.authTimer = setTimeout(() => {
    if (!conn.authenticated) conn.close(4001, "auth timeout")
  }, AUTH_TIMEOUT_MS)

  socket.on("data", (chunk) => {
    if (conn.closed) return
    conn.buffer = conn.buffer.length === 0 ? chunk : Buffer.concat([conn.buffer, chunk])
    try {
      while (!conn.closed) {
        if (conn.buffer.length < 2) return
        const b0 = conn.buffer[0]
        const b1 = conn.buffer[1]
        const fin = (b0 & 0x80) !== 0
        const opcode = b0 & 0x0f
        const masked = (b1 & 0x80) !== 0
        let length = b1 & 0x7f
        let offset = 2
        if (length === 126) {
          if (conn.buffer.length < 4) return
          length = conn.buffer.readUInt16BE(2)
          offset = 4
        } else if (length === 127) {
          if (conn.buffer.length < 10) return
          const big = conn.buffer.readBigUInt64BE(2)
          if (big > BigInt(MAX_WS_MESSAGE_BYTES)) {
            conn.close(1009, "too large")
            return
          }
          length = Number(big)
          offset = 10
        }
        if (!masked) {
          conn.close(1002, "unmasked frame")
          return
        }
        if (length > MAX_WS_MESSAGE_BYTES) {
          conn.close(1009, "too large")
          return
        }
        if (conn.buffer.length < offset + 4 + length) return
        const mask = conn.buffer.subarray(offset, offset + 4)
        offset += 4
        const payload = Buffer.from(conn.buffer.subarray(offset, offset + length))
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3]
        conn.buffer = conn.buffer.subarray(offset + length)
        handleFrame(fin, opcode, payload)
      }
    } catch {
      conn.close(1011, "error")
    }
  })
  socket.on("close", () => {
    if (conn.authTimer) clearTimeout(conn.authTimer)
    conn.closed = true
    if (conn.token && connections.get(conn.token) === conn) connections.delete(conn.token)
  })
  socket.on("error", () => {
    if (conn.token && connections.get(conn.token) === conn) connections.delete(conn.token)
    try {
      socket.destroy()
    } catch {}
  })
  return conn
}

function flushQueue(token) {
  const items = queue.get(token)
  if (!items || items.length === 0) return
  const conn = connections.get(token)
  if (!conn || conn.closed) return
  const now = Date.now()
  for (const item of items) {
    if (item.expiresAt <= now) continue
    conn.sendJson(item.message)
  }
}

const server = http.createServer((req, res) => {
  handleRequest(req, res).catch((error) => {
    if (res.headersSent) {
      res.destroy()
      return
    }
    if (error?.code === "TOO_LARGE") return json(res, 413, { error: "too_large" })
    if (error?.code === "INVALID") return json(res, 400, { error: "invalid_request" })
    return json(res, 500, { error: "unavailable" })
  })
})

server.on("upgrade", (req, socket) => {
  let pathname = ""
  try {
    pathname = new URL(req.url || "/", "http://localhost").pathname
  } catch {
    socket.destroy()
    return
  }
  if (pathname !== `${BASE}/v2/stream`) {
    socket.write("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n")
    socket.destroy()
    return
  }
  const key = req.headers["sec-websocket-key"]
  const version = req.headers["sec-websocket-version"]
  if (req.method !== "GET" || typeof key !== "string" || version !== "13") {
    socket.write("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
    socket.destroy()
    return
  }
  const accept = crypto.createHash("sha1").update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`).digest("base64")
  socket.write(
    "HTTP/1.1 101 Switching Protocols\r\n" +
      "Upgrade: websocket\r\n" +
      "Connection: Upgrade\r\n" +
      `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
  )
  socket.setNoDelay(true)
  createConnection(socket)
})

server.on("clientError", (_error, socket) => {
  try {
    socket.end("HTTP/1.1 400 Bad Request\r\n\r\n")
  } catch {}
})

const heartbeat = setInterval(() => {
  const now = Date.now()
  for (const conn of connections.values()) {
    if (now - conn.lastActivity > IDLE_TIMEOUT_MS) {
      conn.close(1001, "idle timeout")
      continue
    }
    sendFrame(conn, 0x9, Buffer.alloc(0))
  }
  pruneQueue()
}, PING_INTERVAL_MS)
heartbeat.unref?.()

loadQueue()
pruneQueue()
server.listen(PORT, HOST, () => {
  console.log(`notify-relay listening on ${HOST}:${PORT}, public origin ${PUBLIC_ORIGIN}`)
})

function shutdown() {
  saveQueueNow()
  for (const conn of connections.values()) conn.close(1001, "shutdown")
  server.close(() => process.exit(0))
  setTimeout(() => process.exit(0), 1000).unref()
}

process.on("SIGTERM", shutdown)
process.on("SIGINT", shutdown)
