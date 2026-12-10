import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b=self.rfile.read(int(self.headers["Content-Length"]))
        print(self.path,self.headers.get("x-api-key"),self.headers.get("other"),json.dumps(json.loads(b))[:300],flush=True)
        self.send_response(200);self.end_headers();self.wfile.write(b"{}")
    def log_message(self,*a):pass
http.server.HTTPServer(("127.0.0.1",4318),H).serve_forever()
