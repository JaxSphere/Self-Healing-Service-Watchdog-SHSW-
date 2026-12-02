#!/usr/bin/env python3
"""beacon_web.py - "Beacon", the web app SHSW keeps alive in the demo.

Runs as the user service beacon-web.service on 127.0.0.1:8080
(override with BEACON_PORT). Standard library only, no external assets,
so it works offline.

Routes
  GET /            browsers get the Beacon landing page with a live status
                   panel; curl and other non-browser clients get one line of
                   plain text (keeps terminal demos readable)
  GET /api/status  JSON: pid, start time, uptime, requests served
  GET /health      200 "ok" - what SHSW's http_url health check calls
  anything else    404 page

The status panel polls /api/status every 2 s. When the process is killed
it shows "Service unreachable"; when SHSW restarts it, the panel shows the
recovery and the PID change.
"""
import http.server
import json
import os
import socket
import sys
import threading
import time

PORT = int(os.environ.get("BEACON_PORT", "8080"))
STARTED = time.time()
PID = os.getpid()
HOST = socket.gethostname()
VERSION = "2.4.1"

_lock = threading.Lock()
_requests = 0


def count_request():
    """Thread-safe request counter (ThreadingHTTPServer uses one thread per request)."""
    global _requests
    with _lock:
        _requests += 1
        return _requests


def status():
    """Snapshot of this process, served as JSON and rendered into the page."""
    return {
        "service": "beacon-web",
        "version": VERSION,
        "status": "operational",
        "pid": PID,
        "host": HOST,
        "port": PORT,
        "started": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(STARTED)),
        "started_epoch": int(STARTED),
        "uptime_seconds": int(time.time() - STARTED),
        "requests": _requests,
    }


# ---------------------------------------------------------------------------
# Page template. Placeholders like __PID__ are filled with str.replace so the
# CSS/JS braces need no escaping.
# ---------------------------------------------------------------------------
PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Beacon: always-on web service</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%232563eb'/%3E%3Cpath d='M16 7l7 18h-4l-3-8-3 8H9z' fill='white'/%3E%3C/svg%3E">
<style>
  :root {
    --bg: #f7f8fa; --surface: #ffffff; --text: #0f172a; --muted: #5b6478;
    --border: #e3e7ee; --brand: #2563eb; --brand-soft: #e8efff;
    --ok: #15803d; --ok-soft: #e7f6ec; --bad: #b91c1c; --bad-soft: #fdecec;
    --warn: #a16207; --warn-soft: #fdf5e2;
    --shadow: 0 1px 2px rgba(15,23,42,.06), 0 8px 24px rgba(15,23,42,.06);
    color-scheme: light;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --bg: #0b1020; --surface: #121a2e; --text: #e6eaf2; --muted: #9aa5bd;
      --border: #222c44; --brand: #6d9bff; --brand-soft: #1a2747;
      --ok: #4ade80; --ok-soft: #10291c; --bad: #f87171; --bad-soft: #2d1416;
      --warn: #fbbf24; --warn-soft: #2b2310;
      --shadow: 0 1px 2px rgba(0,0,0,.3), 0 8px 24px rgba(0,0,0,.25);
      color-scheme: dark;
    }
  }
  * { box-sizing: border-box; }
  body {
    margin: 0; background: var(--bg); color: var(--text);
    font: 16px/1.6 system-ui, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
  }
  .wrap { max-width: 1080px; margin: 0 auto; padding: 0 20px; }
  a { color: var(--brand); text-decoration: none; }

  /* Header */
  header { background: var(--surface); border-bottom: 1px solid var(--border); position: sticky; top: 0; z-index: 5; }
  header .wrap { display: flex; align-items: center; justify-content: space-between; height: 64px; gap: 16px; }
  .logo { display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 18px; color: var(--text); }
  .logo-mark { width: 30px; height: 30px; border-radius: 8px; background: var(--brand); display: grid; place-items: center; }
  nav { display: flex; gap: 24px; font-size: 15px; }
  nav a { color: var(--muted); }
  nav a:hover { color: var(--text); }
  .pill { display: inline-flex; align-items: center; gap: 8px; padding: 6px 12px; border-radius: 999px;
          font-size: 13px; font-weight: 600; background: var(--ok-soft); color: var(--ok); white-space: nowrap; }
  .pill.down { background: var(--bad-soft); color: var(--bad); }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: currentColor; }
  .pill:not(.down) .dot { animation: pulse 2s infinite; }
  @keyframes pulse { 0%,100% { opacity: 1 } 50% { opacity: .35 } }

  /* Hero */
  .hero { padding: 72px 0 40px; display: grid; grid-template-columns: 1.1fr .9fr; gap: 48px; align-items: center; }
  .eyebrow { color: var(--brand); font-weight: 600; font-size: 14px; letter-spacing: .04em; text-transform: uppercase; }
  h1 { font-size: clamp(32px, 5vw, 48px); line-height: 1.1; margin: 12px 0 16px; letter-spacing: -.02em; }
  .lead { color: var(--muted); font-size: 18px; max-width: 34em; margin: 0 0 28px; }
  .cta { display: flex; gap: 12px; flex-wrap: wrap; }
  .btn { display: inline-block; padding: 11px 20px; border-radius: 10px; font-weight: 600; font-size: 15px; border: 1px solid transparent; }
  .btn.primary { background: var(--brand); color: #fff; }
  .btn.ghost { border-color: var(--border); color: var(--text); background: var(--surface); }

  /* Status card */
  .card { background: var(--surface); border: 1px solid var(--border); border-radius: 16px; box-shadow: var(--shadow); }
  .status { padding: 24px; transition: border-color .3s; }
  .status.down { border-color: var(--bad); }
  .status.recovered { border-color: var(--ok); }
  .status h2 { font-size: 15px; margin: 0; color: var(--muted); font-weight: 600; }
  .status-head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 18px; gap: 12px; }
  .big { font-size: 26px; font-weight: 700; margin: 0 0 18px; }
  .big.ok { color: var(--ok); } .big.bad { color: var(--bad); }
  dl { display: grid; grid-template-columns: 1fr 1fr; gap: 14px 20px; margin: 0; }
  dt { font-size: 12px; text-transform: uppercase; letter-spacing: .05em; color: var(--muted); }
  dd { margin: 2px 0 0; font-weight: 600; font-variant-numeric: tabular-nums; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 15px; }
  .note { margin-top: 18px; padding: 12px 14px; border-radius: 10px; font-size: 14px; display: none; }
  .note.show { display: block; }
  .note.bad { background: var(--bad-soft); color: var(--bad); }
  .note.ok { background: var(--ok-soft); color: var(--ok); }
  .checked { margin-top: 14px; font-size: 12px; color: var(--muted); }

  /* Sections */
  section { padding: 48px 0; }
  .section-title { font-size: 28px; margin: 0 0 8px; letter-spacing: -.01em; }
  .section-sub { color: var(--muted); margin: 0 0 32px; }
  .grid3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 20px; }
  .feature { padding: 24px; }
  .icon { width: 40px; height: 40px; border-radius: 10px; background: var(--brand-soft); color: var(--brand);
          display: grid; place-items: center; margin-bottom: 14px; }
  .feature h3 { margin: 0 0 6px; font-size: 18px; }
  .feature p { margin: 0; color: var(--muted); font-size: 15px; }
  .step-no { font-size: 13px; font-weight: 700; color: var(--brand); }

  .stats { display: grid; grid-template-columns: repeat(4, 1fr); gap: 20px; text-align: center; }
  .stat { padding: 22px 12px; }
  .stat b { display: block; font-size: 28px; letter-spacing: -.02em; }
  .stat span { color: var(--muted); font-size: 14px; }

  footer { border-top: 1px solid var(--border); padding: 28px 0; color: var(--muted); font-size: 14px; margin-top: 24px; }
  footer .wrap { display: flex; justify-content: space-between; gap: 16px; flex-wrap: wrap; }

  @media (max-width: 860px) {
    .hero { grid-template-columns: 1fr; padding-top: 40px; }
    .grid3 { grid-template-columns: 1fr; }
    .stats { grid-template-columns: repeat(2, 1fr); }
    nav { display: none; }
  }
</style>
</head>
<body>
<header>
  <div class="wrap">
    <a class="logo" href="/">
      <span class="logo-mark"><svg width="16" height="16" viewBox="0 0 32 32" aria-hidden="true"><path d="M16 4l9 24h-5l-4-11-4 11H7z" fill="#fff"/></svg></span>
      Beacon
    </a>
    <nav>
      <a href="#status">Status</a>
      <a href="#how">How it stays up</a>
      <a href="#features">Platform</a>
      <a href="/api/status">API</a>
    </nav>
    <span class="pill" id="pill"><span class="dot"></span><span id="pill-text">All systems operational</span></span>
  </div>
</header>

<main class="wrap">
  <div class="hero">
    <div>
      <div class="eyebrow">Self-healing infrastructure</div>
      <h1>A web service that recovers on its own.</h1>
      <p class="lead">Beacon is watched around the clock by the Self-Healing Service Watchdog.
        If it crashes or stops answering, it is restarted automatically and the reason it
        failed is logged, with no one paged at 3&nbsp;a.m.</p>
      <div class="cta">
        <a class="btn primary" href="#status">View live status</a>
        <a class="btn ghost" href="#how">How it works</a>
      </div>
    </div>

    <div class="card status" id="status">
      <div class="status-head">
        <h2>Live service status</h2>
        <span class="pill" id="pill2"><span class="dot"></span><span id="pill2-text">Online</span></span>
      </div>
      <p class="big ok" id="headline">Operational</p>
      <dl>
        <div><dt>Process ID</dt><dd id="pid">__PID__</dd></div>
        <div><dt>Uptime</dt><dd id="uptime">__UPTIME__</dd></div>
        <div><dt>Started</dt><dd id="started">__STARTED__</dd></div>
        <div><dt>Requests served</dt><dd id="requests">__REQUESTS__</dd></div>
        <div><dt>Host</dt><dd>__HOST__</dd></div>
        <div><dt>Endpoint</dt><dd>127.0.0.1:__PORT__</dd></div>
      </dl>
      <div class="note bad" id="note-down">The service is not responding. The watchdog will detect this on its next check and restart it.</div>
      <div class="note ok" id="note-recovered"></div>
      <div class="checked" id="checked">Checking every 2 seconds</div>
    </div>
  </div>

  <section id="how">
    <h2 class="section-title">How Beacon stays up</h2>
    <p class="section-sub">Three steps run on every check, without root and without manual work.</p>
    <div class="grid3">
      <div class="card feature">
        <div class="step-no">STEP 1</div>
        <h3>Detect</h3>
        <p>The watchdog asks systemd whether the service is active, checks that port __PORT__ is listening, and calls the <code>/health</code> endpoint.</p>
      </div>
      <div class="card feature">
        <div class="step-no">STEP 2</div>
        <h3>Recover</h3>
        <p>A failed service is restarted with exponential backoff, and the last journal lines are saved so the log shows exactly why it died.</p>
      </div>
      <div class="card feature">
        <div class="step-no">STEP 3</div>
        <h3>Alert</h3>
        <p>If restarts keep failing, the watchdog stops retrying, marks the service FAILED and sends a desktop alert to the operator.</p>
      </div>
    </div>
  </section>

  <section id="features">
    <h2 class="section-title">Built for reliability</h2>
    <p class="section-sub">Small, dependable building blocks.</p>
    <div class="stats">
      <div class="card stat"><b>&lt; 60 s</b><span>time to detect a crash</span></div>
      <div class="card stat"><b>3</b><span>restart attempts before alerting</span></div>
      <div class="card stat"><b>20</b><span>journal lines kept per failure</span></div>
      <div class="card stat"><b>0</b><span>root privileges needed</span></div>
    </div>
  </section>
</main>

<footer>
  <div class="wrap">
    <span>&copy; 2026 Beacon &middot; v__VERSION__ &middot; Monitored by SHSW</span>
    <span>CIT 244 final project &middot; JaxSphere</span>
  </div>
</footer>

<script>
(function () {
  var knownPid = __PID__, wasDown = false, $ = function (id) { return document.getElementById(id); };

  function fmtUptime(s) {
    var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60), sec = s % 60;
    return (d ? d + "d " : "") + (d || h ? h + "h " : "") + (d || h || m ? m + "m " : "") + sec + "s";
  }
  function setPills(up, text) {
    ["pill", "pill2"].forEach(function (id) { $(id).classList.toggle("down", !up); });
    $("pill-text").textContent = up ? "All systems operational" : "Service disruption";
    $("pill2-text").textContent = text;
  }
  function render(s) {
    $("pid").textContent = s.pid;
    $("uptime").textContent = fmtUptime(s.uptime_seconds);
    $("started").textContent = s.started;
    $("requests").textContent = s.requests.toLocaleString();
    $("headline").textContent = "Operational";
    $("headline").className = "big ok";
    $("note-down").classList.remove("show");
    $("status").classList.remove("down");
    setPills(true, "Online");
    if (s.pid !== knownPid || wasDown) {
      var msg = s.pid !== knownPid
        ? "Recovered: the service was restarted (PID " + knownPid + " → " + s.pid + ") at " + s.started + "."
        : "Connection restored.";
      $("note-recovered").textContent = msg;
      $("note-recovered").classList.add("show");
      $("status").classList.add("recovered");
      knownPid = s.pid;
    }
    wasDown = false;
  }
  function renderDown() {
    wasDown = true;
    $("headline").textContent = "Service unreachable";
    $("headline").className = "big bad";
    $("note-down").classList.add("show");
    $("note-recovered").classList.remove("show");
    $("status").classList.remove("recovered");
    $("status").classList.add("down");
    setPills(false, "Offline");
  }
  function poll() {
    var ctl = new AbortController(), t = setTimeout(function () { ctl.abort(); }, 1500);
    fetch("/api/status", { cache: "no-store", signal: ctl.signal })
      .then(function (r) { if (!r.ok) throw new Error(r.status); return r.json(); })
      .then(render)
      .catch(renderDown)
      .finally(function () {
        clearTimeout(t);
        $("checked").textContent = "Last checked " + new Date().toLocaleTimeString() + " · every 2 seconds";
      });
  }
  poll();
  setInterval(poll, 2000);
})();
</script>
</body>
</html>
"""

NOT_FOUND = r"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>Not found · Beacon</title>
<style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#f7f8fa;color:#0f172a;
font:16px/1.6 system-ui,-apple-system,"Segoe UI",Roboto,Arial,sans-serif;text-align:center;padding:20px}
@media (prefers-color-scheme:dark){body{background:#0b1020;color:#e6eaf2}}
b{font-size:64px;color:#2563eb;display:block;letter-spacing:-.03em}a{color:#2563eb}</style></head>
<body><div><b>404</b><p>That page doesn't exist.</p><p><a href="/">Back to Beacon</a></p></div></body></html>
"""


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "Beacon/" + VERSION

    def _send(self, code, body, ctype):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _wants_html(self):
        # Browsers send "text/html" in Accept; curl sends "*/*".
        return "text/html" in self.headers.get("Accept", "")

    def do_GET(self):  # noqa: N802 (name required by BaseHTTPRequestHandler)
        count_request()
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._send(200, "ok\n", "text/plain; charset=utf-8")
        elif path == "/api/status":
            self._send(200, json.dumps(status(), indent=2) + "\n", "application/json")
        elif path in ("/", "/index.html"):
            s = status()
            if not self._wants_html():
                self._send(200, f"Beacon web is up - pid {PID}, uptime {s['uptime_seconds']}s\n",
                           "text/plain; charset=utf-8")
                return
            page = (PAGE.replace("__PID__", str(PID))
                        .replace("__UPTIME__", f"{s['uptime_seconds']}s")
                        .replace("__STARTED__", s["started"])
                        .replace("__REQUESTS__", str(s["requests"]))
                        .replace("__HOST__", HOST)
                        .replace("__PORT__", str(PORT))
                        .replace("__VERSION__", VERSION))
            self._send(200, page, "text/html; charset=utf-8")
        else:
            if self._wants_html():
                self._send(404, NOT_FOUND, "text/html; charset=utf-8")
            else:
                self._send(404, "not found\n", "text/plain; charset=utf-8")

    def log_message(self, fmt, *args):
        # stderr goes to the journal (journalctl --user -u beacon-web).
        # Skip the browser's 2-second status polling so the journal - and the
        # excerpts SHSW copies from it - stay readable.
        if self.path.startswith("/api/status"):
            return
        sys.stderr.write("beacon-web: %s\n" % (fmt % args))


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    server.daemon_threads = True
    print(f"beacon-web: Beacon v{VERSION} listening on http://127.0.0.1:{PORT} (pid {PID})", flush=True)
    server.serve_forever()
