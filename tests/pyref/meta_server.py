#!/usr/bin/env python3
"""COL-8xx fake cloud metadata / docker daemon. usage: meta_server.py MODE ADDR
MODE ec2|gcp|azure (ADDR = port) or docker (ADDR = unix socket path). Protocol
checks are strict: ec2 needs the IMDSv2 PUT token on every GET, gcp needs
`Metadata-Flavor: Google`, azure needs `Metadata: true`; otherwise 401/403."""
import http.server, json, os, socketserver, sys
mode, addr = sys.argv[1], sys.argv[2]
EC2 = {"accountId": "123456789012", "region": "us-east-1", "availabilityZone": "us-east-1b",
       "instanceId": "i-0abc", "imageId": "ami-1", "instanceType": "m5.large"}
GCP = {"/computeMetadata/v1/project/project-id": "proj-1", "/computeMetadata/v1/instance/zone": "projects/12/zones/europe-west1-c",
       "/computeMetadata/v1/instance/id": "987654", "/computeMetadata/v1/instance/name": "vm-gcp",
       "/computeMetadata/v1/instance/machine-type": "projects/12/machineTypes/e2-medium"}
AZ = {"vmId": "vm-az-id", "location": "westeurope", "name": "vm-az", "subscriptionId": "sub-1", "vmSize": "Standard_D2",
      "resourceGroupName": "rg1", "vmScaleSetName": ""}
class H(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body=b"", ctype="text/plain"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_PUT(self):
        if mode == "ec2" and self.path == "/latest/api/token" and self.headers.get("X-aws-ec2-metadata-token-ttl-seconds"):
            return self._send(200, b"tok-123")
        self._send(404)
    def do_GET(self):
        p = self.path
        if mode == "ec2":
            if self.headers.get("X-aws-ec2-metadata-token") != "tok-123": return self._send(401)
            if p == "/latest/dynamic/instance-identity/document": return self._send(200, json.dumps(EC2, indent=2).encode(), "application/json")
            if p == "/latest/meta-data/hostname": return self._send(200, b"ip-10-0-0-1.ec2.internal")
        elif mode == "gcp":
            if self.headers.get("Metadata-Flavor") != "Google": return self._send(403)
            if p in GCP: return self._send(200, GCP[p].encode())
        elif mode == "azure":
            if self.headers.get("Metadata") != "true": return self._send(400)
            if p.startswith("/metadata/instance/compute?") and "api-version=" in p: return self._send(200, json.dumps(AZ, indent=2).encode(), "application/json")
        self._send(404)
    def log_message(self, *a): pass
if mode == "docker":
    if os.path.exists(addr): os.unlink(addr)
    class UH(H):
        def address_string(self): return "unix"
    class S(socketserver.UnixStreamServer): pass
    class DH(http.server.BaseHTTPRequestHandler):
        def setup(self): super().setup()
        def do_GET(self):
            b = json.dumps({"Name": "dockerhost", "OSType": "linux", "ID": "x"}).encode() if self.path == "/info" else b"{}"
            self.send_response(200 if self.path == "/info" else 404); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
        def log_message(self, *a): pass
        def client_address(self): return ("unix", 0)
    class S2(socketserver.UnixStreamServer):
        def get_request(self):
            r, _ = super().get_request(); return r, ("unix", 0)
    S2(addr, DH).serve_forever()
else:
    http.server.ThreadingHTTPServer(("127.0.0.1", int(addr)), H).serve_forever()
