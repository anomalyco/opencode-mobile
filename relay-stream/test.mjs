import { spawn } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import crypto from "node:crypto"
import assert from "node:assert/strict"
import { fileURLToPath } from "node:url"

const port = 18787
const stateDir = fs.mkdtempSync(path.join(os.tmpdir(), "notify-relay-test-"))
const stateFile = path.join(stateDir, "queue.json")
const sealKey = crypto.randomBytes(32).toString("base64")
const server = spawn(process.execPath, [fileURLToPath(new URL("./server.mjs", import.meta.url))], {
  env: {
    ...process.env,
    PORT: String(port),
    HOST: "127.0.0.1",
    PUBLIC_ORIGIN: `http://127.0.0.1:${port}/notify-relay`,
    SEAL_KEY: sealKey,
    STATE_FILE: stateFile,
  },
  stdio: ["ignore", "pipe", "pipe"],
})
server.stdout.on("data", (d) => process.stdout.write(`[server] ${d}`))
server.stderr.on("data", (d) => process.stderr.write(`[server] ${d}`))

const base = `http://127.0.0.1:${port}/notify-relay`
const token = crypto.randomBytes(32).toString("hex")
const ref = crypto.randomUUID()
const box = Buffer.concat([crypto.randomBytes(12), crypto.randomBytes(24), crypto.randomBytes(16)]).toString("base64")

async function waitForServer() {
  for (let i = 0; i < 50; i++) {
    try {
      const res = await fetch(`${base}/health`)
      if (res.ok) return
    } catch {}
    await new Promise((r) => setTimeout(r, 100))
  }
  throw new Error("server did not start")
}

async function waitForMessage(messages, predicate) {
  for (let i = 0; i < 100; i++) {
    const found = messages.find(predicate)
    if (found) return found
    await new Promise((r) => setTimeout(r, 20))
  }
  throw new Error("message not received")
}

function connect() {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/notify-relay/v2/stream`)
    const messages = []
    ws.addEventListener("open", () => {
      ws.send(JSON.stringify({ type: "auth", token }))
    })
    ws.addEventListener("message", (event) => {
      const value = JSON.parse(String(event.data))
      messages.push(value)
      if (value.type === "push") ws.send(JSON.stringify({ type: "ack", mid: value.mid }))
      if (value.type === "ready") resolve({ ws, messages })
    })
    ws.addEventListener("error", reject)
  })
}

try {
  await waitForServer()
  const reg = await fetch(`${base}/v2/register`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ token, environment: "stream", ref }),
  })
  assert.equal(reg.status, 200)
  const registration = await reg.json()
  assert.ok(registration.callbackURL.startsWith(`${base}/v2/notify/`))
  assert.ok(Date.parse(registration.expiresAt) > Date.now() + 29 * 86400_000)

  // Queued while no device is connected, then flushed on auth.
  const queued = await fetch(registration.callbackURL, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ box }),
  })
  assert.equal(queued.status, 202)
  assert.equal((await queued.json()).status, "queued")

  const client = await connect()
  const first = await waitForMessage(client.messages, (m) => m.type === "push" && m.silent === false)
  assert.equal(first.ref, ref)
  assert.equal(first.box, box)
  assert.equal(first.silent, false)
  assert.equal(typeof first.mid, "string")
  for (let i = 0; i < 50; i++) {
    if ((await (await fetch(`${base}/health`)).json()).queued === 0) break
    await new Promise((r) => setTimeout(r, 20))
  }
  assert.equal((await (await fetch(`${base}/health`)).json()).queued, 0)

  // Delivered live to the authenticated connection.
  const live = await fetch(registration.callbackURL, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ box, silent: true }),
  })
  assert.equal(live.status, 202)
  assert.equal((await live.json()).status, "sent")
  await waitForMessage(client.messages, (m) => m.type === "push" && m.silent === true)

  // Rejects plaintext, tampered capabilities, and wrong environments.
  for (const body of [{ title: "x" }, { box: "not-base64" }, { box, extra: 1 }, [1]]) {
    const res = await fetch(registration.callbackURL, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    })
    assert.equal(res.status, 400)
  }
  const badCap = await fetch(`${base}/v2/notify/${"a".repeat(64)}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ box }),
  })
  assert.equal(badCap.status, 404)
  const badReg = await fetch(`${base}/v2/register`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ token, environment: "fcm", ref }),
  })
  assert.equal(badReg.status, 400)

  client.ws.close()
  console.log("notify-relay smoke test passed")
} finally {
  server.kill("SIGTERM")
  await new Promise((r) => setTimeout(r, 300))
  fs.rmSync(stateDir, { recursive: true, force: true })
}
