"""Raw HTTP/2 server for multiplexing tests (3 concurrent gRPC streams).

Usage: raw_h2_mux_server.py --name N --scenario S
Scenarios:
  ooo   all 3 streams complete; replies sent in reverse order of stream id
  win   SETTINGS_INITIAL_WINDOW_SIZE=1000; per-stream WINDOW_UPDATE only after
        1000 bytes were received on that stream (checks stream-level control)
  rst   stream 3 is answered with RST_STREAM(2); 1 and 5 succeed
  max   SETTINGS_MAX_CONCURRENT_STREAMS=1; each stream is answered when it
        ends; records the max number of simultaneously open streams
Each reply message is text "sid=..;bytes=..;viol=..;maxopen=..;order=..".
"""
import argparse
import os
import socket
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from raw_h2_server import frame, lit, recvn, read_frame  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--scenario", required=True)
    a = ap.parse_args()
    sc = a.scenario
    prefix = "/tmp/mojo_otel_" + a.name
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", 0))
    ls.listen(1)
    with open(prefix + ".pid", "w") as f:
        f.write(str(os.getpid()))
    with open(prefix + ".port.tmp", "w") as f:
        f.write(str(ls.getsockname()[1]))
    os.rename(prefix + ".port.tmp", prefix + ".port")
    ls.settimeout(60)
    s, _ = ls.accept()
    s.settimeout(30)

    settings = b""
    if sc == "win":
        settings = struct.pack(">HI", 4, 1000)
    elif sc == "max":
        settings = struct.pack(">HI", 3, 1)
    s.sendall(frame(4, 0, 0, settings))
    s.sendall(frame(8, 0, 0, struct.pack(">I", 1 << 30)))
    assert recvn(s, 24) == b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

    N = 3
    granted = {}
    got = {}
    ended = []
    open_now = set()
    maxopen = 0
    viol = 0
    order = []
    replied = set()
    rst_done = False

    def reply(sid):
        replied.add(sid)
        open_now.discard(sid)
        order.append(sid)
        rep = ("sid=%d;bytes=%d;viol=%d;maxopen=%d;order=%s" % (
            sid, got[sid], viol, maxopen, ",".join(map(str, order)))).encode()
        msg = b"\x00" + struct.pack(">I", len(rep)) + rep
        s.sendall(frame(1, 4, sid, b"\x88" + lit(b"content-type", b"application/grpc")))
        s.sendall(frame(0, 0, sid, msg))
        s.sendall(frame(1, 5, sid, lit(b"grpc-status", b"0")))

    total = N if sc != "rst" else N - 1
    try:
        while True:
            t, fl, sid, pl = read_frame(s)
            if t == 4 and not fl & 1:
                s.sendall(frame(4, 1, 0))
            elif t == 6 and not fl & 1:
                s.sendall(frame(6, 1, 0, pl))
            elif t == 1:
                got[sid] = 0
                granted[sid] = 1000 if sc == "win" else 65535
                open_now.add(sid)
                maxopen = max(maxopen, len(open_now))
                if sc == "rst" and sid == 3:
                    s.sendall(frame(3, 0, sid, struct.pack(">I", 2)))
                    open_now.discard(sid)
                    replied.add(sid)
            elif t == 0:
                if sid in replied:
                    continue
                got[sid] += len(pl)
                if got[sid] > granted[sid]:
                    viol += 1
                if sc == "win" and got[sid] == granted[sid] and not fl & 1:
                    s.sendall(frame(8, 0, sid, struct.pack(">I", 1000)))
                    granted[sid] += 1000
                if fl & 1:
                    ended.append(sid)
                    if sc in ("max", "rst"):
                        reply(sid)
                    elif len(ended) == N:
                        for x in sorted(ended, reverse=True):
                            reply(x)
            if len(replied) == N:
                break
    except Exception as e:
        print("server error", e, file=sys.stderr)
    try:
        s.settimeout(3)
        while True:
            read_frame(s)
    except Exception:
        pass


if __name__ == "__main__":
    main()
