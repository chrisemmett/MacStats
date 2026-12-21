#!/usr/bin/env python3
"""MacStats: a local server that streams this Mac's hardware stats to a web dashboard.

Runs the native `macstats-probe` helper (built from probe/probe.m on first run),
keeps a rolling history in memory and serves:

    GET /                 the dashboard (static/)
    GET /api/stats        latest sample + system info + top processes
    GET /api/history      last N samples (default 300 = 5 minutes at 1 Hz)

Usage: python3 server.py [--port 8765] [--host 127.0.0.1] [--interval 1]
Standard library only; no pip installs.
"""

import argparse
import json
import os
import subprocess
import sys
import threading
import time
from collections import deque
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

ROOT = os.path.dirname(os.path.abspath(__file__))
PROBE_SRC = os.path.join(ROOT, "probe", "probe.m")
PROBE_BIN = os.path.join(ROOT, "bin", "macstats-probe")
STATIC_DIR = os.path.join(ROOT, "static")
HISTORY_LEN = 300


def build_probe():
    """Compile the probe if it is missing or older than its source."""
    if os.path.exists(PROBE_BIN) and os.path.getmtime(PROBE_BIN) >= os.path.getmtime(PROBE_SRC):
        return
    os.makedirs(os.path.dirname(PROBE_BIN), exist_ok=True)
    print("Building macstats-probe…", flush=True)
    subprocess.run(
        ["clang", "-O2", "-fobjc-arc", "-framework", "Foundation", "-framework", "IOKit",
         PROBE_SRC, "-o", PROBE_BIN],
        check=True,
    )


class Collector:
    def __init__(self, interval):
        self.interval = interval
        self.lock = threading.Lock()
        self.info = {}
        self.latest = None
        self.history = deque(maxlen=HISTORY_LEN)
        self.processes = []
        self.error = None

    def start(self):
        threading.Thread(target=self._run_probe, daemon=True).start()
        threading.Thread(target=self._run_processes, daemon=True).start()

    def _run_probe(self):
        while True:
            try:
                proc = subprocess.Popen(
                    [PROBE_BIN, "-i", str(self.interval)],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1,
                )
                for line in proc.stdout:
                    try:
                        msg = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    with self.lock:
                        if msg.get("type") == "info":
                            self.info = msg
                        else:
                            self.latest = msg
                            self.history.append(compact(msg))
                            self.error = None
                proc.wait()
                err = proc.stderr.read().strip()
                with self.lock:
                    self.error = f"probe exited ({proc.returncode}) {err}"
            except Exception as exc:  # keep the server alive whatever happens
                with self.lock:
                    self.error = f"probe failed: {exc}"
            time.sleep(2)

    def _run_processes(self):
        """Top processes by CPU, refreshed every 2 seconds via ps."""
        while True:
            try:
                out = subprocess.run(
                    ["ps", "-Aceo", "pid=,pcpu=,pmem=,rss=,comm=", "-r"],
                    capture_output=True, text=True, timeout=5,
                ).stdout
                procs = []
                for line in out.splitlines()[:12]:
                    parts = line.split(None, 4)
                    if len(parts) == 5:
                        pid, cpu, mem, rss, name = parts
                        procs.append({"pid": int(pid), "cpu": float(cpu), "mem": float(mem),
                                      "rss": int(rss) * 1024, "name": name})
                with self.lock:
                    self.processes = procs
            except Exception:
                pass
            time.sleep(2)

    def snapshot(self):
        with self.lock:
            return {
                "info": self.info.get("system", {}),
                "smc": self.info.get("smc"),
                "sample": self.latest,
                "processes": self.processes,
                "error": self.error,
            }

    def get_history(self, n):
        with self.lock:
            return list(self.history)[-n:]


def compact(s):
    """The slice of a sample that the charts need, to keep /api/history small."""
    t = s.get("thermals", {}).get("groups", {})
    fans = s.get("fans") or []
    mem = s.get("memory", {})
    return {
        "time": s.get("time"),
        "cpu": s.get("cpu", {}).get("usage"),
        "gpu": s.get("gpu", {}).get("usage"),
        "mem": (mem["used"] / mem["total"] * 100) if mem.get("total") else None,
        "cpuTemp": (t.get("cpu") or {}).get("max"),
        "gpuTemp": (t.get("gpu") or {}).get("max"),
        "fan": max((f.get("rpm") or 0 for f in fans), default=None),
        "power": (s.get("power") or {}).get("system"),
        "netIn": s.get("network", {}).get("inRate"),
        "netOut": s.get("network", {}).get("outRate"),
        "diskRead": s.get("disk", {}).get("readRate"),
        "diskWrite": s.get("disk", {}).get("writeRate"),
    }


def make_handler(collector):
    class Handler(SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=STATIC_DIR, **kwargs)

        def log_message(self, fmt, *args):
            pass  # polling every second would flood the console

        def _json(self, payload):
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            url = urlparse(self.path)
            if url.path == "/api/stats":
                return self._json(collector.snapshot())
            if url.path == "/api/history":
                n = int(parse_qs(url.query).get("n", [HISTORY_LEN])[0])
                return self._json(collector.get_history(max(1, min(n, HISTORY_LEN))))
            return super().do_GET()

    return Handler


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default="127.0.0.1", help="bind address (default 127.0.0.1, local only)")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--interval", type=float, default=1.0, help="sample interval in seconds")
    args = ap.parse_args()

    if sys.platform != "darwin":
        sys.exit("MacStats only runs on macOS.")
    build_probe()

    collector = Collector(args.interval)
    collector.start()
    server = ThreadingHTTPServer((args.host, args.port), make_handler(collector))
    print(f"MacStats running at http://{args.host}:{args.port}  (Ctrl+C to stop)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
