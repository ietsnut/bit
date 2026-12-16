// Pairs one Mac with its phones. Frames are end-to-end encrypted; the relay only forwards bytes
// and tells phones whether the Mac is online with the plain text frames "mac:1" and "mac:0".
import { DurableObject } from "cloudflare:workers"

type Env = { ROOM: DurableObjectNamespace<Room> }

export class Room extends DurableObject<Env> {
  async fetch(req: Request) {
    const role = new URL(req.url).searchParams.get("role") === "mac" ? "mac" : "phone"
    const { 0: client, 1: server } = new WebSocketPair()
    if (role === "mac") for (const ws of this.ctx.getWebSockets("mac")) ws.close(4000, "replaced")
    this.ctx.acceptWebSocket(server, [role])
    if (role === "mac") this.status(true)
    else server.send(this.ctx.getWebSockets("mac").length ? "mac:1" : "mac:0")
    return new Response(null, { status: 101, webSocket: client })
  }

  webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer) {
    if (typeof msg === "string") return
    const to = this.ctx.getTags(ws)[0] === "mac" ? "phone" : "mac"
    for (const peer of this.ctx.getWebSockets(to)) try { peer.send(msg) } catch {}
  }

  webSocketClose(ws: WebSocket) { this.gone(ws) }
  webSocketError(ws: WebSocket) { this.gone(ws) }

  private gone(ws: WebSocket) {
    if (this.ctx.getTags(ws)[0] === "mac" && !this.ctx.getWebSockets("mac").some(w => w !== ws && w.readyState === WebSocket.OPEN)) this.status(false)
  }

  private status(on: boolean) {
    for (const peer of this.ctx.getWebSockets("phone")) try { peer.send(on ? "mac:1" : "mac:0") } catch {}
  }
}

export default {
  fetch(req: Request, env: Env) {
    const room = new URL(req.url).pathname.match(/^\/([0-9a-f]{64})$/)?.[1]
    if (!room || req.headers.get("Upgrade") !== "websocket") return new Response(null, { status: 404 })
    return env.ROOM.get(env.ROOM.idFromName(room)).fetch(req)
  },
}
