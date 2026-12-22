"""Exporter against a stub Plex server: python3 -m unittest discover -s tests"""
import contextlib
import importlib.util
import io
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("exporter", ROOT / "docker/exporter/exporter.py")
exporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exporter)

TOKEN = "secret-token"


def track(session, key, state="playing", **extra):
    return {"Session": {"id": session}, "ratingKey": key, "title": f"Track {key}", "parentTitle": "Album",
            "grandparentTitle": "Artist", "librarySectionTitle": "terra_incognita", "User": {"title": "igor"},
            "Player": {"title": "Phone", "product": "Plexamp", "state": state}} | extra


class ExporterTest(unittest.TestCase):
    def setUp(self):
        self.sessions = []
        self.requests = []
        test = self

        class Plex(BaseHTTPRequestHandler):
            def do_GET(self):
                test.requests.append(self.path)
                authorized = self.headers.get("X-Plex-Token") == TOKEN
                if self.path == "/identity":
                    # The token must not travel where it is not needed.
                    test.assertIsNone(self.headers.get("X-Plex-Token"))
                    body = {"claimed": True, "version": "1.43.6"}
                elif not authorized:
                    self.send_error(401)
                    return
                elif self.path == "/status/sessions":
                    body = {"Metadata": test.sessions} if test.sessions else {"size": 0}
                elif self.path == "/library/sections":
                    body = {"Directory": [{"key": "1", "type": "artist", "title": 'terra "x"'},
                                          {"key": "2", "type": "movie", "title": "films"}]}
                else:
                    body = {"size": 0, "totalSize": int(self.path.split("type=")[1].split("&")[0])}
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps({"MediaContainer": body}).encode())

            def log_message(self, *args):
                pass

        self.server = HTTPServer(("127.0.0.1", 0), Plex)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.token_file = Path(directory.name) / "token"
        self.token_file.write_text(TOKEN + "\n")
        self.now = 0
        self.exporter = exporter.Exporter(f"http://127.0.0.1:{self.server.server_port}", self.token_file,
                                          clock=lambda: self.now)

    def poll(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.exporter.poll()
        self.assertNotIn(TOKEN, output.getvalue() + self.exporter.text)
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_metrics(self):
        self.sessions = [track("a", "1"), track("b", "2", "paused", TranscodeSession={})]
        self.poll()
        for line in ('plex_up 1', 'plex_claimed 1', 'plex_authorized 1', 'plex_server_info{version="1.43.6"} 1',
                     'plex_sessions{state="playing"} 1', 'plex_sessions{state="paused"} 1',
                     'plex_sessions{state="buffering"} 0', 'plex_transcode_sessions 1',
                     'plex_library_items{library="terra \\"x\\"",type="album"} 9',
                     'plex_library_items{library="terra \\"x\\"",type="track"} 10'):
            self.assertIn(line + "\n", self.exporter.text)
        # People and tracks belong in the log only.
        for private in ("igor", "Phone", "Track 1", "films"):
            self.assertNotIn(private, self.exporter.text)

    def test_each_started_track_is_logged_once(self):
        self.sessions = [track("a", "1", originalTitle="Guest")]
        self.assertEqual([(e["event"], e["user"], e["artist"], e["track"]) for e in self.poll()],
                         [("track_started", "igor", "Guest", "Track 1")])
        self.sessions = [track("a", "1", "paused")]
        self.assertEqual(self.poll(), [])
        self.sessions = [track("a", "2"), track("b", "2")]
        self.assertEqual([e["track"] for e in self.poll()], ["Track 2", "Track 2"])
        self.sessions = []
        self.assertEqual(self.poll(), [])

    def test_libraries_are_counted_every_five_minutes(self):
        self.poll()
        self.now = exporter.LIBRARY_SECONDS - 1
        self.poll()
        self.assertEqual(self.requests.count("/library/sections"), 1)
        self.now += 1
        self.poll()
        self.assertEqual(self.requests.count("/library/sections"), 2)

    def test_missing_token_then_recovery_without_restart(self):
        self.token_file.unlink()
        self.assertEqual([(e["event"], e["reason"]) for e in self.poll()], [("poll_failed", "HTTP 401")])
        self.assertIn("plex_up 1\n", self.exporter.text)
        self.assertIn("plex_authorized 0\n", self.exporter.text)
        self.assertNotIn("plex_sessions", self.exporter.text)
        self.assertEqual(self.poll(), [])  # not repeated
        self.token_file.write_text(TOKEN)
        self.assertEqual([e["event"] for e in self.poll()], ["poll_recovered"])
        self.assertIn("plex_authorized 1\n", self.exporter.text)

    def test_plex_down(self):
        self.server.shutdown()
        self.server.server_close()
        self.assertEqual([e["event"] for e in self.poll()], ["poll_failed"])
        self.assertEqual([line for line in self.exporter.text.splitlines() if line[0] != "#"], ["plex_up 0"])


if __name__ == "__main__":
    unittest.main()
