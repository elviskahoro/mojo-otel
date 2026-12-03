"""Test gRPC server (grpcio) for the mojo-otel h2/grpc test-suite.

Usage: grpc_server.py --name N [--tls] [--max-secs 120]
Writes /tmp/mojo_otel_<N>.port (when listening) and .pid; with --tls also
writes /tmp/mojo_otel_<N>_ca.pem (self-signed CA that signed the server cert,
SAN = localhost + 127.0.0.1).
"""
import argparse
import datetime
import ipaddress
import os
import sys
import threading
import time
from concurrent import futures

import grpc
from google.protobuf import descriptor_pb2, descriptor_pool, message_factory

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from arrow_pb import BatchArrowRecords, BatchStatus  # noqa: E402

IDENT = lambda b: b  # raw bytes (de)serializers


def echo_bidi(req_iter, ctx):
    for m in req_iter:
        yield m


def length_bidi(req_iter, ctx):
    for m in req_iter:
        yield str(len(m)).encode()


def echo_unary(req, ctx):
    return req


def fail(req_iter, ctx):
    for m in req_iter:
        ctx.abort(grpc.StatusCode.NOT_FOUND, "missing thing 100%")
    return


def echo_then_status(req_iter, ctx):
    for m in req_iter:
        yield m
        break
    ctx.set_trailing_metadata((("x-trailer", "tv"),))
    ctx.set_code(grpc.StatusCode.RESOURCE_EXHAUSTED)
    ctx.set_details("quota gone")


def slow(req_iter, ctx):
    for m in req_iter:
        time.sleep(3)
        yield m


def headers_echo(req_iter, ctx):
    md = dict(ctx.invocation_metadata())
    for m in req_iter:
        rem = ctx.time_remaining()
        yield ("x-test=%s;timeout=%s" % (
            md.get("x-test", ""),
            "yes" if rem is not None else "no")).encode()


def arrow_logs(req_iter, ctx):
    """OTAP-shaped: ack every BatchArrowRecords with an OK BatchStatus."""
    for m in req_iter:
        b = BatchArrowRecords()
        b.ParseFromString(m)
        st = BatchStatus()
        st.batch_id = b.batch_id
        st.status_code = 0
        st.status_message = "ok:%d:%d" % (len(b.arrow_payloads),
                                          sum(len(p.record) for p in b.arrow_payloads))
        yield st.SerializeToString()


def echo_gzip(req_iter, ctx):
    """Echo, compressing responses with gzip (grpc-encoding: gzip)."""
    ctx.set_compression(grpc.Compression.Gzip)
    for m in req_iter:
        yield m


def encoding_report(req_iter, ctx):
    """Reply with the request's grpc-encoding / grpc-accept-encoding metadata."""
    md = dict(ctx.invocation_metadata())
    for m in req_iter:
        yield ("enc=%s;accept=%s;len=%d" % (
            md.get("grpc-encoding", ""), md.get("grpc-accept-encoding", ""),
            len(m))).encode()


def server_streams_many(req_iter, ctx):
    for m in req_iter:
        n = int(m.decode())
        for i in range(n):
            yield (b"%d:" % i) + b"x" * 1000


def delay_echo(req_iter, ctx):
    """First message = decimal milliseconds to sleep before echoing the rest
    (out-of-order completion tests)."""
    first = True
    delay = 0
    for m in req_iter:
        if first:
            delay = int(m.decode()) / 1000.0
            first = False
            continue
        time.sleep(delay)
        yield m


def cancel_rpc(req_iter, ctx):
    """Cancel the RPC on the first message (server sends RST_STREAM)."""
    for m in req_iter:
        ctx.cancel()
        return


def unary_len(req, ctx):
    return str(len(req)).encode()


METHODS = {
    "/test.Echo/DelayEcho": grpc.stream_stream_rpc_method_handler(delay_echo, IDENT, IDENT),
    "/test.Echo/Cancel": grpc.stream_stream_rpc_method_handler(cancel_rpc, IDENT, IDENT),
    "/test.Echo/UnaryLen": grpc.unary_unary_rpc_method_handler(unary_len, IDENT, IDENT),
    "/test.Echo/Bidi": grpc.stream_stream_rpc_method_handler(echo_bidi, IDENT, IDENT),
    "/test.Echo/Len": grpc.stream_stream_rpc_method_handler(length_bidi, IDENT, IDENT),
    "/test.Echo/Unary": grpc.unary_unary_rpc_method_handler(echo_unary, IDENT, IDENT),
    "/test.Echo/Fail": grpc.stream_stream_rpc_method_handler(fail, IDENT, IDENT),
    "/test.Echo/EchoThenStatus": grpc.stream_stream_rpc_method_handler(echo_then_status, IDENT, IDENT),
    "/test.Echo/Slow": grpc.stream_stream_rpc_method_handler(slow, IDENT, IDENT),
    "/test.Echo/Headers": grpc.stream_stream_rpc_method_handler(headers_echo, IDENT, IDENT),
    "/test.Echo/EchoGzip": grpc.stream_stream_rpc_method_handler(echo_gzip, IDENT, IDENT),
    "/test.Echo/Encoding": grpc.stream_stream_rpc_method_handler(encoding_report, IDENT, IDENT),
    "/test.Echo/Many": grpc.stream_stream_rpc_method_handler(server_streams_many, IDENT, IDENT),
    "/opentelemetry.proto.experimental.arrow.v1.ArrowLogsService/ArrowLogs":
        grpc.stream_stream_rpc_method_handler(arrow_logs, IDENT, IDENT),
}


class Handler(grpc.GenericRpcHandler):
    def service(self, details):
        return METHODS.get(details.method)


def make_certs(prefix):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID

    now = datetime.datetime.now(datetime.timezone.utc)
    ca_key = ec.generate_private_key(ec.SECP256R1())
    ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "mojo-otel test CA")])
    ca = (x509.CertificateBuilder().subject_name(ca_name).issuer_name(ca_name)
          .public_key(ca_key.public_key()).serial_number(x509.random_serial_number())
          .not_valid_before(now - datetime.timedelta(days=1))
          .not_valid_after(now + datetime.timedelta(days=2))
          .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
          .sign(ca_key, hashes.SHA256()))
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (x509.CertificateBuilder()
            .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "localhost")]))
            .issuer_name(ca_name).public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=2))
            .add_extension(x509.SubjectAlternativeName([
                x509.DNSName("localhost"),
                x509.IPAddress(ipaddress.ip_address("127.0.0.1"))]), critical=False)
            .sign(ca_key, hashes.SHA256()))
    pem = serialization.Encoding.PEM
    with open(prefix + "_ca.pem", "wb") as f:
        f.write(ca.public_bytes(pem))
    return (key.private_bytes(pem, serialization.PrivateFormat.PKCS8,
                              serialization.NoEncryption()),
            cert.public_bytes(pem))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--tls", action="store_true")
    ap.add_argument("--max-streams", type=int, default=0)
    ap.add_argument("--max-secs", type=int, default=120)
    a = ap.parse_args()
    prefix = "/tmp/mojo_otel_" + a.name
    opts = [("grpc.max_receive_message_length", -1),
            ("grpc.max_send_message_length", -1)]
    if a.max_streams > 0:
        opts.append(("grpc.max_concurrent_streams", a.max_streams))
    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=32),
        handlers=[Handler()],
        options=opts,
    )
    if a.tls:
        key, cert = make_certs(prefix)
        port = server.add_secure_port(
            "127.0.0.1:0", grpc.ssl_server_credentials([(key, cert)]))
    else:
        port = server.add_insecure_port("127.0.0.1:0")
    server.start()
    with open(prefix + ".pid", "w") as f:
        f.write(str(os.getpid()))
    tmp = prefix + ".port.tmp"
    with open(tmp, "w") as f:
        f.write(str(port))
    os.rename(tmp, prefix + ".port")
    server.wait_for_termination(timeout=a.max_secs)
    os._exit(0)


if __name__ == "__main__":
    main()
