#!/usr/bin/env python3
"""Loopback listener for scripts/test-idempotency.sh (#42).

argv: PORTFILE LOGFILE MODEFILE. Serves /openapi.json (a spec whose startRun
carries x-idempotency-key → getRun), and:
  POST /api/runs        first call 504 (ambiguous), later calls 201 {"started": issue}
  GET  /api/runs/{key}  mode "applied" → 200 {"key": key, "state": "running"}; else 404
  POST /api/plain       always 504 (no extension)
Each request is appended to LOGFILE as "METHOD PATH". Exits 3 if it cannot bind.
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

posts = {"n": 0}


def spec(base):
    return {
        "openapi": "3.0.3", "info": {"title": "idem", "version": "1"},
        "servers": [{"url": base + "/api"}],
        "paths": {
            "/runs": {"post": {
                "operationId": "startRun", "x-cli": {"command": ["run", "start"]},
                "x-idempotency-key": {"field": "issue", "lookup": "getRun", "lookupParam": "key"},
                "requestBody": {"required": True, "content": {"application/json": {"schema": {
                    "type": "object", "required": ["issue"],
                    "properties": {"issue": {"type": "string"}}}}}},
                "responses": {"201": {"description": "ok", "content": {"application/json": {
                    "schema": {"type": "object"}}}}}}},
            "/runs/{key}": {"get": {
                "operationId": "getRun",
                "parameters": [{"name": "key", "in": "path", "required": True, "schema": {"type": "string"}}],
                "responses": {"200": {"description": "ok", "content": {"application/json": {
                    "schema": {"type": "object"}}}}}}},
            "/plain": {"post": {
                "operationId": "startPlain", "x-cli": {"command": ["plain", "start"]},
                "requestBody": {"content": {"application/json": {"schema": {
                    "type": "object", "properties": {"issue": {"type": "string"}}}}}},
                "responses": {"200": {"description": "ok"}}}},
        },
    }


class Handler(BaseHTTPRequestHandler):
    def _reply(self, status, obj):
        body = json.dumps(obj).encode() if obj is not None else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        with open(sys.argv[2], "a", encoding="utf-8", newline="\n") as f:
            f.write(f"{self.command} {self.path}\n")
        if self.path == "/openapi.json":
            return self._reply(200, spec(f"http://127.0.0.1:{self.server.server_address[1]}"))
        if self.command == "POST" and self.path == "/api/runs":
            posts["n"] += 1
            if posts["n"] == 1:
                return self._reply(504, {"title": "gateway timeout"})
            return self._reply(201, {"started": json.loads(raw or b"{}").get("issue")})
        if self.command == "GET" and self.path.startswith("/api/runs/"):
            mode = open(sys.argv[3], encoding="utf-8").read().strip()
            if mode == "applied":
                return self._reply(200, {"key": self.path[len("/api/runs/"):], "state": "running"})
            return self._reply(404, {"title": "not found"})
        if self.path == "/reset":
            posts["n"] = 0
            return self._reply(200, {})
        if self.path == "/api/plain":
            return self._reply(504, {"title": "gateway timeout"})
        return self._reply(404, {"title": "no route"})

    do_GET = do_POST = _handle

    def log_message(self, *args):
        pass


try:
    srv = HTTPServer(("127.0.0.1", 0), Handler)
except OSError as e:
    print(f"bind failed: {e}", file=sys.stderr)
    sys.exit(3)
tmp = sys.argv[1] + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(str(srv.server_address[1]))
os.replace(tmp, sys.argv[1])
srv.serve_forever()
