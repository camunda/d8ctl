#!/usr/bin/env python3
"""Out-of-process loopback listener for scripts/test-wire.sh (#11).

Binds 127.0.0.1 on an ephemeral port, exits 3 if the socket can't bind, writes the port to argv[1] once
listening, and appends each request as one JSON line
{"method", "path", "headers": [[name, value], ...]} to argv[2]. Replies 200
with an empty JSON object. Runs until killed.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def _record(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        with open(sys.argv[2], "a", encoding="utf-8") as f:
            f.write(json.dumps({"method": self.command, "path": self.path,
                                "headers": [[k, v] for k, v in self.headers.items()]}) + "\n")
        body = b"{}"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = _record

    def log_message(self, *args):
        pass


try:
    srv = HTTPServer(("127.0.0.1", 0), Handler)
except OSError as e:  # loopback unavailable: the only startup failure the test may skip
    print(f"bind failed: {e}", file=sys.stderr)
    sys.exit(3)
tmp = sys.argv[1] + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(str(srv.server_address[1]))
import os
os.replace(tmp, sys.argv[1])
srv.serve_forever()
