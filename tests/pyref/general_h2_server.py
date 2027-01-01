"""Raw HTTP/2 (h2c prior-knowledge) test server for the general client
(issue #99). Usage: general_h2_server.py NAME SCENARIO

Scenarios:
  echo   reply body is the request body echoed, plus an x-trailer trailer
  big    reply is 300_000 bytes of 'y' in DATA frames, honouring the
         client's stream/connection windows (reads WINDOW_UPDATEs while
         sending); writes the WINDOW_UPDATE count to PREFIX.wu
Each connection is handled until EOF; streams reply as they end.
"""
import argparse
import os
import socket
import ssl
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from raw_h2_server import frame, lit, recvn, read_frame  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--scenario", required=True)
    ap.add_argument("--tls-cert", default="")
    ap.add_argument("--tls-key", default="")
    a = ap.parse_args()
    prefix = "/tmp/mojo_otel_" + a.name
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", 0))
    ls.listen(4)
    if a.tls_cert:
        # ALPN offers only h2: a client offering "h2,http/1.1" must pick h2.
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(a.tls_cert, a.tls_key)
        ctx.set_alpn_protocols(["h2"])
        ls = ctx.wrap_socket(ls, server_side=True)
    with open(prefix + ".pid", "w") as f:
        f.write(str(os.getpid()))
    with open(prefix + ".port.tmp", "w") as f:
        f.write(str(ls.getsockname()[1]))
    os.rename(prefix + ".port.tmp", prefix + ".port")
    ls.settimeout(120)

    while True:
        try:
            s, _ = ls.accept()
        except socket.timeout:
            return
        s.settimeout(60)
        try:
            handle(s, a.scenario, prefix)
        except Exception as e:
            print("h2 server error", e, file=sys.stderr)
        finally:
            s.close()


def handle(s, sc, prefix):
    s.sendall(frame(4, 0, 0, b""))
    s.sendall(frame(8, 0, 0, struct.pack(">I", 1 << 30)))
    assert recvn(s, 24) == b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    bodies = {}
    ended = []
    wu_count = [0]
    conn_window = [65535]
    stream_window = {}

    def pump_nondata():
        """Read one frame; handle connection-level frames."""
        t, fl, sid, pl = read_frame(s)
        if t == 4 and not fl & 1:
            s.sendall(frame(4, 1, 0))
        elif t == 6 and not fl & 1:
            s.sendall(frame(6, 1, 0, pl))
        elif t == 8:
            wu_count[0] += 1
            inc = struct.unpack(">I", pl[:4])[0] & 0x7FFFFFFF
            if sid == 0:
                conn_window[0] += inc
            elif sid in stream_window:
                stream_window[sid] += inc
        return t, fl, sid, pl

    def send_data(sid, payload):
        off = 0
        while off < len(payload):
            while conn_window[0] <= 0 or stream_window.get(sid, 65535) <= 0:
                pump_nondata()
            n = min(16384, len(payload) - off, conn_window[0],
                    stream_window.get(sid, 65535))
            flags = 0
            s.sendall(frame(0, flags, sid, payload[off:off + n]))
            conn_window[0] -= n
            stream_window[sid] = stream_window.get(sid, 65535) - n
            off += n

    def reply(sid):
        s.sendall(frame(1, 4, sid, b"\x88" + lit(b"content-type", b"text/plain")))
        if sc == "big":
            # 300_000 bytes; last DATA carries END_STREAM via trailers head.
            send_data(sid, b"y" * 300000)
        else:
            send_data(sid, b"h2echo:" + bodies.get(sid, b""))
        s.sendall(frame(1, 5, sid, lit(b"x-trailer", b"h2-done")))
        with open(prefix + ".wu", "w") as f:
            f.write(str(wu_count[0]))

    try:
        while True:
            t, fl, sid, pl = read_frame(s)
            if t == 4 and not fl & 1:
                s.sendall(frame(4, 1, 0))
            elif t == 6 and not fl & 1:
                s.sendall(frame(6, 1, 0, pl))
            elif t == 8:
                wu_count[0] += 1
                inc = struct.unpack(">I", pl[:4])[0] & 0x7FFFFFFF
                if sid == 0:
                    conn_window[0] += inc
                elif sid in stream_window:
                    stream_window[sid] += inc
            elif t == 3:  # RST_STREAM: drop the stream
                bodies.pop(sid, None)
                stream_window.pop(sid, None)
                if sid in ended:
                    ended.remove(sid)
            elif t == 1:
                bodies.setdefault(sid, b"")
                stream_window.setdefault(sid, 65535)
                if fl & 1:
                    ended.append(sid)
                    reply(sid)
            elif t == 0:
                bodies[sid] = bodies.get(sid, b"") + pl
                if fl & 1:
                    ended.append(sid)
                    reply(sid)
    except (socket.timeout, ConnectionResetError, BrokenPipeError):
        pass


if __name__ == "__main__":
    main()
