"""Prometheus metrics and a listening log for one Plex server.

Metrics have no user or track labels (infra-telemetry, docs/telemetry-contract.md). Who listens to
what goes to stdout instead, one JSON object per started track, and reaches Loki from there.

Environment: PLEX_URL, PLEX_TOKEN_FILE. The token file is read before every poll, so a new token
needs no restart. Without a token only the public metrics (up, claimed, version) are available.
"""
import json
import os
import signal
import sys
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 9594
POLL_SECONDS = 10
LIBRARY_SECONDS = 300
ITEM_TYPES = {"artist": 8, "album": 9, "track": 10}
STATES = ("playing", "paused", "buffering")


def log(level, event, **fields):
    print(json.dumps({"level": level, "event": event, **fields}, ensure_ascii=False), flush=True)


def escape(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


class Exporter:
    def __init__(self, url, token_file, clock=time.monotonic):
        self.url = url.rstrip("/")
        self.token_file = token_file
        self.clock = clock
        self.playing = set()
        self.libraries = []
        self.libraries_at = None
        self.problem = None
        self.text = self.render(up=0)

    def token(self):
        try:
            with open(self.token_file, encoding="utf-8") as stream:
                return stream.read().strip()
        except OSError:
            return ""

    def get(self, path, token):
        headers = {"Accept": "application/json"}
        if token:
            headers["X-Plex-Token"] = token
        with urllib.request.urlopen(urllib.request.Request(self.url + path, headers=headers), timeout=10) as response:
            return json.load(response)["MediaContainer"]

    def poll(self):
        """Refresh the metrics. A failure changes them but never stops the exporter."""
        values = {"up": 0}
        problem = None
        try:
            identity = self.get("/identity", "")
            values = {"up": 1, "claimed": int(bool(identity.get("claimed"))), "version": identity.get("version", "")}
            token = self.token()
            sessions = self.get("/status/sessions", token).get("Metadata", [])
            values["authorized"] = 1
            values["sessions"] = sessions
            self.report_started(sessions)
            if self.libraries_at is None or self.clock() - self.libraries_at >= LIBRARY_SECONDS:
                self.libraries = self.count_libraries(token)
                self.libraries_at = self.clock()
        except urllib.error.HTTPError as error:
            problem = f"HTTP {error.code}"
            if values["up"]:
                values["authorized"] = values.get("authorized", int(error.code not in (401, 403)))
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            problem = type(error).__name__
        if problem != self.problem:  # once per change, not every poll
            log("warning" if problem else "info", "poll_failed" if problem else "poll_recovered", reason=problem or "")
            self.problem = problem
        self.text = self.render(**values)

    def report_started(self, sessions):
        current = set()
        for item in sessions:
            key = (item.get("Session", {}).get("id") or item.get("sessionKey"), item.get("ratingKey"))
            current.add(key)
            if key not in self.playing:
                player = item.get("Player", {})
                log("info", "track_started", user=item.get("User", {}).get("title", ""),
                    artist=item.get("originalTitle") or item.get("grandparentTitle", ""),
                    album=item.get("parentTitle", ""), track=item.get("title", ""),
                    library=item.get("librarySectionTitle", ""), player=player.get("title", ""),
                    app=player.get("product", ""), transcoding="TranscodeSession" in item)
        self.playing = current

    def count_libraries(self, token):
        counts = []
        for section in self.get("/library/sections", token).get("Directory", []):
            if section.get("type") != "artist":
                continue
            for name, number in ITEM_TYPES.items():
                page = self.get(f"/library/sections/{int(section['key'])}/all?type={number}"
                                "&X-Plex-Container-Start=0&X-Plex-Container-Size=0", token)
                counts.append((section["title"], name, int(page.get("totalSize", page.get("size", 0)))))
        return counts

    def render(self, up, claimed=None, version=None, authorized=None, sessions=None):
        lines = []

        def metric(name, text, samples):
            lines.extend((f"# HELP {name} {text}", f"# TYPE {name} gauge"))
            for labels, value in samples:
                rendered = ",".join(f'{key}="{escape(item)}"' for key, item in labels.items())
                lines.append(f"{name}{{{rendered}}} {value}" if rendered else f"{name} {value}")

        metric("plex_up", "Whether Plex answers.", [({}, up)])
        if claimed is not None:
            metric("plex_claimed", "Whether the server is bound to a Plex account.", [({}, claimed)])
            metric("plex_server_info", "Plex version.", [({"version": version}, 1)])
        if authorized is not None:
            metric("plex_authorized", "Whether Plex accepts the exporter's token.", [({}, authorized)])
        if sessions is not None:
            states = [item.get("Player", {}).get("state") for item in sessions]
            metric("plex_sessions", "Active sessions by player state.",
                   [({"state": state}, states.count(state)) for state in STATES])
            metric("plex_transcode_sessions", "Active sessions that Plex converts.",
                   [({}, sum("TranscodeSession" in item for item in sessions))])
        if up and self.libraries:
            metric("plex_library_items", "Items in each music library.",
                   [({"library": library, "type": kind}, count) for library, kind, count in self.libraries])
        return "\n".join(lines) + "\n"


def handler(exporter):
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            body = {"/metrics": exporter.text, "/healthz": "ok\n"}.get(self.path)
            self.send_response(200 if body else 404)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.end_headers()
            self.wfile.write((body or "not found\n").encode())

        def log_message(self, *args):
            pass

    return Handler


def main():
    # As PID 1 Python ignores SIGTERM by default, and every update would wait for the hard kill.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    exporter = Exporter(os.environ["PLEX_URL"], os.environ["PLEX_TOKEN_FILE"])
    threading.Thread(target=ThreadingHTTPServer(("", PORT), handler(exporter)).serve_forever, daemon=True).start()
    log("info", "started", plex=exporter.url)
    while True:
        exporter.poll()
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
