"""Run the maintenance suite against a temporary loopback-only HTTPS Responses service."""
import http.server
import json
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading

class Provider(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        assert not self.headers.get("Authorization") and self.path == "/v1"
        self.send_response(200)
        self.end_headers()
        self.server.checked = True

    def do_POST(self):
        assert self.path in ("/v1/responses", "/v1/chat/completions", "/v1/redirect", "/v1/redirect/responses")
        assert self.headers.get("Authorization") == "Bearer synthetic-secret"
        body = self.rfile.read(int(self.headers["Content-Length"]))
        assert b"synthetic-status-marker" in body and b"custom-qa" in body
        if self.path.startswith("/v1/redirect"):
            self.send_response(307)
            self.send_header("Location", "/forbidden")
            self.end_headers()
            self.server.redirect += 1
            return
        if self.path == "/v1/chat/completions":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps(dict(choices=[dict(finish_reason="stop",
                message=dict(role="assistant", content="Fixture result"))])).encode())
            self.server.chat = True
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        answer = dict(summary="Fixture result", evidenceIDs=["S1"], observations=[], hypotheses=[],
                      checks=[], recoveryChecks=[], nextSteps=[], missingInformation=None)
        item = dict(id="msg_1", type="message", role="assistant", status="completed",
                    content=[dict(type="output_text", text=json.dumps(answer))])
        for event in [dict(type="response.created", response=dict(id="resp_1")),
                      dict(type="response.output_item.done", item=item, output_index=0),
                      dict(type="response.completed", response=dict(id="resp_1", status="completed", output=[item]))]:
            self.wfile.write(("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n").encode())
        self.server.called = True

with tempfile.TemporaryDirectory() as tmp, http.server.HTTPServer(("127.0.0.1", 0), Provider) as server:
    folder = Path(tmp).resolve()
    def openssl(*args):
        subprocess.run(["openssl", *args], cwd=folder, check=True, capture_output=True)
    openssl("req","-x509","-newkey","rsa:2048","-nodes","-days","1","-subj","/CN=Fixture CA",
            "-addext","basicConstraints=critical,CA:TRUE","-keyout","ca.key","-out","ca.pem")
    openssl("req","-newkey","rsa:2048","-nodes","-subj","/CN=localhost","-keyout","server.key","-out","server.csr")
    (folder / "ext").write_text("subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n")
    openssl("x509","-req","-in","server.csr","-CA","ca.pem","-CAkey","ca.key","-CAcreateserial",
            "-extfile","ext","-days","1","-out","server.pem")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(folder / "server.pem", folder / "server.key")
    server.socket = context.wrap_socket(server.socket,server_side=True)
    server.called = server.checked = False
    threading.Thread(target=server.serve_forever,daemon=True).start()
    env = dict(os.environ, LEODECK_CUSTOM_BASE=f"https://127.0.0.1:{server.server_port}/v1",
               LEODECK_CUSTOM_CA=str(folder / "ca.pem"))
    with http.server.HTTPServer(("127.0.0.1", 0), Provider) as plain:
        plain.called = plain.checked = plain.chat = False
        plain.redirect = 0
        threading.Thread(target=plain.serve_forever,daemon=True).start()
        env["LEODECK_HTTP_BASE"] = f"http://127.0.0.1:{plain.server_port}/v1"
        subprocess.run(["./scripts/test-maintenance.command"], check=True, env=env)
        assert plain.checked and plain.called and plain.chat and plain.redirect == 2
        print("PASS loopback HTTP service and API with redirects disabled")
    assert server.checked and server.called
    print("PASS loopback HTTPS target, anonymous HEAD and dedicated bearer verified")
