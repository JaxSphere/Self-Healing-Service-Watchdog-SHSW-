#!/usr/bin/env python3
"""demo_web.py - tiny HTTP server used to demonstrate SHSW.

Runs as the user service demo-web.service and listens on 127.0.0.1:8080
(override with DEMO_PORT).

  GET /health  -> 200 "ok"          (what SHSW's http_url check calls)
  GET /        -> 200 greeting with the PID, so you can see it changed
"""
import http.server
import os
import sys

PORT = int(os.environ.get("DEMO_PORT", "8080"))


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 (name required by BaseHTTPRequestHandler)
        if self.path == "/health":
            body = b"ok\n"
        else:
            body = f"Hello from demo-web, pid {os.getpid()}\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        # stderr ends up in the journal (journalctl --user -u demo-web)
        sys.stderr.write("demo-web: %s\n" % (fmt % args))


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"demo-web: listening on http://127.0.0.1:{PORT} (pid {os.getpid()})", flush=True)
    server.serve_forever()
