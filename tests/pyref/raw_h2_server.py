"""Minimal raw HTTP/2 server for protocol-level tests of the Mojo h2 client.

Usage: raw_h2_server.py --name N --scenario S
Scenarios: window, frame32, framedefault, ping, goaway, rst, split, bighdr.
Serves exactly one connection, one request stream. The response (when the
scenario produces one) is a gRPC reply whose single message is a text report
of what the server observed.
"""
import argparse
import os
import socket
import struct
import sys


def frame(t, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([t, flags]) + struct.pack(">I", sid) + payload


def lit(name, value):  # literal header without indexing, new name, no huffman
    return b"\x00" + bytes([len(name)]) + name + bytes([len(value)]) + value


def lit_long(name, value):
    def i7(n):
        if n < 127:
            return bytes([n])
        out = bytearray([127]); n -= 127
        while n >= 128:
            out.append((n & 0x7F) | 0x80); n >>= 7
        out.append(n)
        return bytes(out)
    return b"\x00" + i7(len(name)) + name + i7(len(value)) + value


def recvn(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise EOFError
        b += c
    return b


def read_frame(s):
    h = recvn(s, 9)
    ln = int.from_bytes(h[:3], "big")
    return h[3], h[4], int.from_bytes(h[5:9], "big") & 0x7FFFFFFF, recvn(s, ln)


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
    if sc == "window":
        settings = struct.pack(">HI", 4, 1000) + struct.pack(">HI", 5, 20000)
    elif sc == "frame32":
        settings = struct.pack(">HI", 4, 1 << 20) + struct.pack(">HI", 5, 32768)
    s.sendall(frame(4, 0, 0, settings))
    if sc == "frame32":
        s.sendall(frame(8, 0, 0, struct.pack(">I", 1 << 20)))
    if sc == "ping":
        s.sendall(frame(6, 0, 0, b"PINGPONG"))

    assert recvn(s, 24) == b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    st = dict(bytes=0, frames=0, maxframe=0, viol=0, hdr_frames=0, cont=0, hdr_bytes=0,
              ping_ack=0, settings_ack=0, window_updates=0, peer_push=-1,
              flag0=-1, hdr_gzip=0)
    granted = 1000 if sc == "window" else 1 << 30
    sid = 0
    ended = False
    while True:
        t, fl, fsid, pl = read_frame(s)
        if t == 4:
            if fl & 1:
                st["settings_ack"] += 1
            else:
                i = 0
                while i + 6 <= len(pl):
                    ident, val = struct.unpack(">HI", pl[i:i + 6]); i += 6
                    if ident == 2:
                        st["peer_push"] = val
                s.sendall(frame(4, 1, 0))
        elif t == 6:
            if fl & 1 and pl == b"PINGPONG":
                st["ping_ack"] = 1
            elif not fl & 1:
                s.sendall(frame(6, 1, 0, pl))
        elif t == 8:
            st["window_updates"] += 1
        elif t == 1:
            sid = fsid
            st["hdr_frames"] += 1
            st["hdr_bytes"] += len(pl)
            if b"gzip" in pl:
                st["hdr_gzip"] = 1
            if sc == "goaway":
                s.sendall(frame(7, 0, 0, struct.pack(">II", 0, 11) + b"calm down"))
                break
            if sc == "rst":
                s.sendall(frame(3, 0, sid, struct.pack(">I", 2)))
                break
        elif t == 9:
            st["cont"] += 1
            st["hdr_bytes"] += len(pl)
        elif t == 0:
            if st["flag0"] < 0 and pl:
                st["flag0"] = pl[0]
            st["bytes"] += len(pl); st["frames"] += 1
            st["maxframe"] = max(st["maxframe"], len(pl))
            if st["bytes"] > granted:
                st["viol"] += 1
            if sc == "window" and st["bytes"] == granted:
                s.sendall(frame(8, 0, sid, struct.pack(">I", 1000)))
                granted += 1000
            if fl & 1:
                ended = True
        if ended and (sc != "ping" or st["ping_ack"] or True):
            if sc == "ping":
                # give the PING ack a moment to arrive if it is queued behind DATA
                pass
            break
    if sc in ("goaway", "rst"):
        # stay up briefly so the client sees the frame, not a reset
        import time; time.sleep(1.0)
        return
    # a ping ack may still be in flight; drain without blocking too long
    if sc == "ping":
        s.settimeout(0.3)
        try:
            while not st["ping_ack"]:
                t, fl, fsid, pl = read_frame(s)
                if t == 6 and fl & 1:
                    st["ping_ack"] = 1
        except Exception:
            pass
    report = ";".join("%s=%s" % kv for kv in st.items()).encode()
    msg = b"\x00" + struct.pack(">I", len(report)) + report
    hdrs = b"\x88" + lit(b"content-type", b"application/grpc")
    if sc == "split":
        extra = b"".join(lit(b"x-pad-%d" % i, b"v" * 50) for i in range(10))
        blob = hdrs + extra
        cut = len(blob) // 3
        s.sendall(frame(1, 0, sid, blob[:cut]))
        s.sendall(frame(9, 0, sid, blob[cut:2 * cut]))
        s.sendall(frame(9, 4, sid, blob[2 * cut:]))
        # padded DATA (pad length 7), split in two frames
        half = len(msg) // 2
        s.sendall(frame(0, 8, sid, bytes([7]) + msg[:half] + b"\x00" * 7))
        s.sendall(frame(0, 8, sid, bytes([3]) + msg[half:] + b"\x00" * 3))
        tr = lit(b"grpc-status", b"0") + lit_long(b"x-big", b"t" * 300)
        cut = 20
        s.sendall(frame(1, 1, sid, tr[:cut]))
        s.sendall(frame(9, 4, sid, tr[cut:]))
    else:
        s.sendall(frame(1, 4, sid, hdrs))
        s.sendall(frame(0, 0, sid, msg))
        s.sendall(frame(1, 5, sid, lit(b"grpc-status", b"0")))
    try:
        s.settimeout(5)
        while True:
            read_frame(s)
    except Exception:
        pass


if __name__ == "__main__":
    main()
