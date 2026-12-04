"""Reference OpAMP server (stdlib asyncio + the protobuf runtime generated from
the real opamp.proto in tests/pyref/gen). Serves OpAMP over WebSocket and over
plain HTTP on one port, optionally TLS; records every AgentToServer message and
pushes remote config.

  opamp_server.py --port 15001 --log /tmp/x.jsonl [--tls DIR] [--config-file F]
                  [--extra name=path ...] [--ping] [--fragment]
                  [--unavailable N] [--retry-after-ms MS] [--no-remote-config]
                  [--max-secs 300]

Remote config: the content of --config-file (key "") and --extra files is
offered to every agent; whenever those files change (checked every 100 ms) it
is pushed at once to connected WebSocket agents and in the next response to
HTTP agents. The hash is sha256 over the contents. An agent whose last reported
hash already equals the current one is not sent it again.
A flag file `<log>.fullstate` (when it exists) makes the next response request
ReportFullState and removes the file.

Every received message is appended to --log as one JSON line:
  {"kind":"a2s","transport":"ws|http","seq":..,"msg":{...MessageToDict...},"hex":"..."}
and server-side events as {"kind":"event","event":"pong|connect|close|http_post", ...}.
"""
import argparse
import asyncio
import base64
import hashlib
import json
import os
import ssl
import struct
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "gen"))
from google.protobuf import json_format  # noqa: E402
from opamp.v1 import opamp_pb2 as pb  # noqa: E402

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
SERVER_CAPS = 0x1 | 0x2 | 0x4

args = None
conns = {}  # uid(bytes) -> {"ws": writer or None, "hash": last offered hash}
state = {"unavail_left": 0, "cfg": None, "mtimes": None}


def log(rec):
    rec["time"] = time.time()
    with open(args.log, "a") as f:
        f.write(json.dumps(rec) + "\n")


def read_config():
    """Current remote config (files dict + hash) from disk, or None."""
    files = {}
    if args.config_file and os.path.exists(args.config_file):
        with open(args.config_file, "rb") as f:
            files[""] = f.read()
    for e in args.extra:
        name, path = e.split("=", 1)
        if os.path.exists(path):
            with open(path, "rb") as f:
                files[name] = f.read()
    if not files:
        return None
    h = hashlib.sha256()
    for k in sorted(files):
        h.update(k.encode() + b"\0" + files[k] + b"\0")
    return files, h.digest()


def build_response(uid, a2s=None, force_config=False):
    r = pb.ServerToAgent(instance_uid=uid, capabilities=SERVER_CAPS)
    if os.path.exists(args.log + ".fullstate"):
        os.remove(args.log + ".fullstate")
        r.flags |= pb.ServerToAgentFlags_ReportFullState
    if args.report_full_state_always:
        r.flags |= pb.ServerToAgentFlags_ReportFullState
    if args.send_ignored:
        r.connection_settings.hash = b"hh"
        r.connection_settings.opamp.destination_endpoint = "wss://other.example/v1/opamp"
        r.connection_settings.own_metrics.destination_endpoint = "http://m.example"
        r.packages_available.all_packages_hash = b"x"
        r.custom_capabilities.capabilities.append("io.example.x")
    cfg = state["cfg"]
    if cfg and not args.no_remote_config:
        files, h = cfg
        c = conns.setdefault(uid, {"ws": None, "hash": None, "reported": None})
        reported = None
        if a2s is not None and a2s.HasField("remote_config_status"):
            reported = a2s.remote_config_status.last_remote_config_hash
            c["reported"] = reported
        if force_config or (c["hash"] != h and c.get("reported") != h):
            for k, v in files.items():
                r.remote_config.config.config_map[k].body = v
                r.remote_config.config.config_map[k].content_type = "text/yaml"
            r.remote_config.config_hash = h
            c["hash"] = h
            log({"kind": "event", "event": "push", "hash": h.hex()[:8], "files": {k: len(v) for k, v in files.items()},
                 "forced": force_config})
    return r


def frame(opcode, payload, fin=True):
    b0 = (0x80 if fin else 0) | opcode
    n = len(payload)
    if n < 126:
        return bytes([b0, n]) + payload
    if n < 65536:
        return bytes([b0, 126]) + struct.pack(">H", n) + payload
    return bytes([b0, 127]) + struct.pack(">Q", n) + payload


async def ws_send(writer, msg):
    data = b"\x00" + msg.SerializeToString()
    if args.fragment and len(data) > 3:
        k = len(data) // 3
        writer.write(frame(2, data[:k], fin=False))
        writer.write(frame(0, data[k:2 * k], fin=False))
        writer.write(frame(0, data[2 * k:], fin=True))
    else:
        writer.write(frame(2, data))
    await writer.drain()


async def read_frame(reader):
    h = await reader.readexactly(2)
    fin = h[0] & 0x80
    op = h[0] & 0x0F
    masked = h[1] & 0x80
    n = h[1] & 0x7F
    if n == 126:
        n = struct.unpack(">H", await reader.readexactly(2))[0]
    elif n == 127:
        n = struct.unpack(">Q", await reader.readexactly(8))[0]
    mask = await reader.readexactly(4) if masked else b""
    payload = await reader.readexactly(n)
    if masked:
        payload = bytes(c ^ mask[i & 3] for i, c in enumerate(payload)) if n < 4096 else _unmask(payload, mask)
    return fin, op, payload, bool(masked)


def _unmask(payload, mask):
    # fast path for large payloads
    m = (mask * ((len(payload) // 4) + 1))[:len(payload)]
    return (int.from_bytes(payload, "big") ^ int.from_bytes(m, "big")).to_bytes(len(payload), "big")


def record(msg, raw, transport):
    log({"kind": "a2s", "transport": transport, "seq": msg.sequence_num,
         "msg": json_format.MessageToDict(msg, preserving_proto_field_name=True),
         "hex": raw.hex() if len(raw) < 20000 else "", "size": len(raw)})


async def serve_ws(reader, writer, headers):
    key = headers["sec-websocket-key"].encode()
    accept = base64.b64encode(hashlib.sha1(key + GUID).digest()).decode()
    writer.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  "Sec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())
    await writer.drain()
    log({"kind": "event", "event": "connect", "headers": {k: v for k, v in headers.items()}})
    uid = None
    first = True
    buf = b""
    try:
        while True:
            fin, op, payload, masked = await read_frame(reader)
            if not masked:
                log({"kind": "event", "event": "unmasked_frame"})
            if op == 8:
                log({"kind": "event", "event": "close_frame", "payload": payload.hex()})
                writer.write(frame(8, payload))
                await writer.drain()
                break
            if op == 9:
                writer.write(frame(10, payload))
                await writer.drain()
                continue
            if op == 10:
                log({"kind": "event", "event": "pong", "payload": payload.decode(errors="replace")})
                continue
            buf += payload
            if not fin:
                continue
            data, buf = buf, b""
            # header: varint 0
            if not data or data[0] != 0:
                log({"kind": "event", "event": "bad_header", "first": data[:1].hex()})
                continue
            raw = data[1:]
            a2s = pb.AgentToServer.FromString(raw)
            record(a2s, raw, "ws")
            uid = a2s.instance_uid
            c = conns.setdefault(uid, {"ws": None, "hash": None, "reported": None})
            c["ws"] = writer
            if first and args.ping:
                writer.write(frame(9, b"hi"))
            first = False
            if a2s.HasField("agent_disconnect"):
                continue
            if state["unavail_left"] > 0:
                state["unavail_left"] -= 1
                r = pb.ServerToAgent(instance_uid=uid)
                r.error_response.type = pb.ServerErrorResponseType_Unavailable
                r.error_response.error_message = "try later"
                r.error_response.retry_info.retry_after_nanoseconds = args.retry_after_ms * 1000000
                await ws_send(writer, r)
                continue
            await ws_send(writer, build_response(uid, a2s))
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        if uid in conns and conns[uid].get("ws") is writer:
            conns[uid]["ws"] = None
        log({"kind": "event", "event": "close"})
        try:
            writer.close()
        except Exception:
            pass


async def serve_http(reader, writer, method, path, headers):
    while True:
        if headers.get("transfer-encoding", "").lower() == "chunked":
            body = b""
            while True:
                size = int((await reader.readline()).strip().split(b";")[0], 16)
                if size == 0:
                    await reader.readline()
                    break
                body += await reader.readexactly(size)
                await reader.readexactly(2)
        else:
            n = int(headers.get("content-length", "0"))
            body = await reader.readexactly(n) if n else b""
        out, status, extra = b"", 200, ""
        if method != "POST":
            status = 405
        else:
            a2s = pb.AgentToServer.FromString(body)
            record(a2s, body, "http")
            log({"kind": "event", "event": "http_post", "content_type": headers.get("content-type", ""),
                 "path": path, "headers": dict(headers)})
            if a2s.HasField("agent_disconnect"):
                pass
            elif state["unavail_left"] > 0:
                state["unavail_left"] -= 1
                status = 503
                extra = "Retry-After: %d\r\n" % max(1, args.retry_after_ms // 1000)
            else:
                out = build_response(a2s.instance_uid, a2s).SerializeToString()
        phrase = {200: "OK", 405: "Method Not Allowed", 503: "Service Unavailable"}[status]
        writer.write(("HTTP/1.1 %d %s\r\nContent-Type: application/x-protobuf\r\nContent-Length: %d\r\n%s\r\n"
                      % (status, phrase, len(out), extra)).encode() + out)
        await writer.drain()
        try:
            head = await reader.readuntil(b"\r\n\r\n")
        except (asyncio.IncompleteReadError, ConnectionError):
            return
        method, path, headers = parse_head(head)


def parse_head(head):
    lines = head.decode("latin1").split("\r\n")
    method, path, _ = lines[0].split(" ", 2)
    headers = {}
    for l in lines[1:]:
        if ":" in l:
            k, v = l.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return method, path, headers


async def handle(reader, writer):
    try:
        head = await reader.readuntil(b"\r\n\r\n")
        method, path, headers = parse_head(head)
        if headers.get("upgrade", "").lower() == "websocket":
            await serve_ws(reader, writer, headers)
        else:
            await serve_http(reader, writer, method, path, headers)
    except (asyncio.IncompleteReadError, ConnectionError, ssl.SSLError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def watcher():
    """Push changed config files to connected WebSocket agents."""
    while True:
        cur = read_config()
        old = state["cfg"]
        if (cur is None) != (old is None) or (cur and old and cur[1] != old[1]):
            state["cfg"] = cur
            if cur:
                for uid, c in list(conns.items()):
                    w = c.get("ws")
                    if w is not None:
                        try:
                            await ws_send(w, build_response(uid, None, force_config=True))
                        except Exception:
                            pass
        await asyncio.sleep(0.1)


async def main():
    state["cfg"] = read_config()
    ctx = None
    if args.tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(os.path.join(args.tls, "server.pem"), os.path.join(args.tls, "server.key"))
    state["unavail_left"] = args.unavailable
    server = await asyncio.start_server(handle, "127.0.0.1", args.port, ssl=ctx, reuse_address=True,
                                        limit=1 << 26)
    with open(args.log + ".ready", "w") as f:
        f.write(str(os.getpid()))
    asyncio.create_task(watcher())
    async with server:
        await asyncio.wait_for(server.serve_forever(), timeout=args.max_secs)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--tls", default="")
    ap.add_argument("--config-file", default="")
    ap.add_argument("--extra", action="append", default=[])
    ap.add_argument("--ping", action="store_true")
    ap.add_argument("--fragment", action="store_true")
    ap.add_argument("--unavailable", type=int, default=0)
    ap.add_argument("--retry-after-ms", type=int, default=1000)
    ap.add_argument("--no-remote-config", action="store_true")
    ap.add_argument("--send-ignored", action="store_true")
    ap.add_argument("--report-full-state-always", action="store_true")
    ap.add_argument("--max-secs", type=int, default=300)
    args = ap.parse_args()
    if os.path.exists(args.log + ".ready"):
        os.remove(args.log + ".ready")
    try:
        asyncio.run(main())
    except (asyncio.TimeoutError, KeyboardInterrupt):
        pass
