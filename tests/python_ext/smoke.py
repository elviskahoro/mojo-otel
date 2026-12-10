# Manual smoke test: run receiver.py (port 4318) in another process, then this.
# The receiver must be a separate process: the extension holds the GIL while posting.
import mojo_otel_python as m
t=m.Telemetry(endpoint="http://127.0.0.1:4318/",service_name="svc",environment="staging",headers_text="x-api-key=secret, other=1")
t.log(20,"hello");t.log(40,"bad");t.record_operation("webhook.resend",0.3,"ok");t.record_operation("webhook.resend",1.2,"error")
t.flush();t.flush();print("done")
