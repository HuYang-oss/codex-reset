"""Run real Codex app-server lock tests against an isolated loopback HTTP fixture."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
import threading
import time

class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        # Leave the test turn active long enough to exercise cross-process locking.
        time.sleep(6)
        self.send_error(400, "Synthetic Codex Rest test response")

    def do_GET(self):
        self.send_error(404)

with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    upstream = Path(__file__).resolve().parents[2]
    blocked_proxy = "http://127.0.0.1:1"
    settings = {
        "CODEXRESET_LIVE_TEST": "1",
        "CODEXRESET_LIVE_FIXTURE_URL": f"http://127.0.0.1:{server.server_port}/v1",
        "NO_PROXY": "127.0.0.1,localhost",
        "no_proxy": "127.0.0.1,localhost",
    }
    for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
        settings[name] = blocked_proxy
    try:
        result = subprocess.run(["./test.sh", "--disable-sandbox", "--no-parallel",
                                 "--filter", "LiveLockIntegrationTests"],
                                cwd=upstream, env={**os.environ, **settings})
    finally:
        server.shutdown()
        worker.join()
    raise SystemExit(result.returncode)
