"""Serve only the candidate and its release metadata on an ephemeral loopback port."""
import json
import os
import shutil
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

image = Path("candidate.dmg")


class Feed(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/latest":
            body = json.dumps({
                "tag_name": "v" + os.environ["CANDIDATE_VERSION"],
                "assets": [{"name": "CodexSwitcher.dmg", "url": origin + "/CodexSwitcher.dmg"}],
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/CodexSwitcher.dmg":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(image.stat().st_size))
            self.end_headers()
            with image.open("rb") as stream:
                shutil.copyfileobj(stream, self.wfile)
        else:
            self.send_error(404)


with HTTPServer(("127.0.0.1", 0), Feed) as server:
    origin = f"http://127.0.0.1:{server.server_port}"
    Path("origin.tmp").write_text(origin)
    Path("origin.tmp").rename("origin")
    server.serve_forever()
