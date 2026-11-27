#!/usr/bin/env python3
"""为 X 项目专题提供只读本机 Discovery API，不采集真实 X 数据。"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import os
import signal
import sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path
from typing import Any


def load_fixture(path: Path) -> bytes:
    body = path.read_bytes()
    json.loads(body)
    return body


class FixtureHandler(BaseHTTPRequestHandler):
    server_version = "StarcatXFixture/1"
    catalog: bytes = b""
    sources: dict[int, bytes] = {}
    api_keys: set[str] = set()

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self.send_json({"status": "ok"}, encode=False)
            return
        if self.path == "/api/v1/ping":
            self.send_json({"status": "ok", "version": "fixture"}, encode=False)
            return
        if not self._authorized():
            self.send_json({"error": {"code": "UNAUTHORIZED", "message": "Invalid API key"}}, status=401, encode=False)
            return
        if self.path == "/api/v1/discovery/x-projects/bulk":
            self.send_json(self.catalog, raw=True)
            return
        prefix = "/api/v1/discovery/x-projects/repos/"
        if self.path.startswith(prefix):
            suffix = self.path[len(prefix):].split("?", 1)[0]
            try:
                repo_id = int(suffix)
                revision = int(self._query("revision", required=True))
            except ValueError:
                self.send_json(
                    {"error": {"code": "INVALID_ARGUMENTS", "message": "Repository ID and revision must be positive"}},
                    status=400,
                    encode=False,
                )
                return
            if revision != 1:
                self.send_json(
                    {"error": {"code": "X_PROJECTS_REVISION_CHANGED", "message": "Reload the catalog"}},
                    status=409,
                    encode=False,
                )
                return
            body = self.sources.get(repo_id)
            if body is None:
                self.send_json(
                    {"error": {"code": "X_PROJECTS_NOT_FOUND", "message": "Repository is not in this catalog"}},
                    status=404,
                    encode=False,
                )
                return
            self.send_json(body, raw=True)
            return
        self.send_json({"error": {"code": "NOT_FOUND", "message": "Unknown endpoint"}}, status=404, encode=False)

    def _authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        return header == "Bearer starcat-local-fixture" or "starcat-local-fixture" in self.api_keys

    def _query(self, name: str, *, required: bool = False) -> str | None:
        query = self.path.split("?", 1)[1] if "?" in self.path else ""
        for item in query.split("&"):
            key, separator, value = item.partition("=")
            if key == name and separator:
                return value
        return None if required else ""

    def send_json(
        self, value: Any | bytes, status: int = 200, encode: bool = True, raw: bool = False
    ) -> None:
        body = value if isinstance(value, bytes) else json.dumps(value).encode("utf-8")
        if not raw:
            body = json.dumps({"schema_version": 1, "data": value}).encode("utf-8")
        etag = "W/\"" + hashlib.sha256(body).hexdigest() + "\""
        if self.headers.get("If-None-Match", "").strip() in {"*", etag}:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("ETag", etag)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Vary", "Accept-Encoding")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: Any) -> None:
        sys.stderr.write("%s - %s\n" % (self.address_string(), format % args))


def main() -> int:
    root = Path(__file__).resolve().parents[1]
    default_fixtures = root / "docs/2-产品/需求讨论/X探索入口/fixtures"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixtures", type=Path, default=default_fixtures)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=5017)
    parser.add_argument("--api-key", default="starcat-local-fixture")
    arguments = parser.parse_args()

    FixtureHandler.catalog = load_fixture(arguments.fixtures / "catalog.json")
    FixtureHandler.api_keys = {arguments.api_key}
    for path in arguments.fixtures.glob("sources-*.json"):
        body = load_fixture(path)
        envelope = json.loads(body)
        repo_id = int(envelope["data"]["repo_id"])
        FixtureHandler.sources[repo_id] = body

    server = ThreadingHTTPServer((arguments.host, arguments.port), FixtureHandler)
    signal.signal(signal.SIGTERM, lambda *_: server.shutdown())
    signal.signal(signal.SIGINT, lambda *_: server.shutdown())
    print(
        f"X fixture listening on http://{arguments.host}:{arguments.port}; "
        f"API key={arguments.api_key}; Discovery custom URL=http://{arguments.host}:{arguments.port}",
        flush=True,
    )
    print(f"Catalog ETag W/{hashlib.sha256(FixtureHandler.catalog).hexdigest()}", flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    os.environ.setdefault("PYTHONUNBUFFERED", "1")
    raise SystemExit(main())
