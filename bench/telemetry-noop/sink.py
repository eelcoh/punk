#!/usr/bin/env python3
"""Private loopback OTLP JSON sink, accepting and counting rather than retaining payloads."""
import http.server
import json


def empty():
    return dict(trace_posts=0, metric_posts=0, spans=0, dropped_spans=0, errors=0)


class Sink(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, data):
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path not in ("/stats", "/reset"):
            self.reply(404, {})
            return
        if self.path == "/reset":
            self.server.stats = empty()
        self.reply(200, self.server.stats)

    def do_POST(self):
        try:
            size = int(self.headers["Content-Length"])
            assert 0 < size <= 2 * 1024 * 1024
            data = json.loads(self.rfile.read(size))
            if self.path == "/v1/traces":
                resources = data["resourceSpans"]
                spans = [span for resource in resources for scope in resource["scopeSpans"] for span in scope["spans"]]
                assert spans
                self.server.stats["trace_posts"] += 1
                self.server.stats["spans"] += len(spans)
            elif self.path == "/v1/metrics":
                resources = data["resourceMetrics"]
                metrics = [metric for resource in resources for scope in resource["scopeMetrics"] for metric in scope["metrics"]]
                assert metrics
                self.server.stats["metric_posts"] += 1
                for metric in metrics:
                    if metric["name"] == "punk.telemetry.dropped_spans":
                        total = sum(int(point["asInt"]) for point in metric["sum"]["dataPoints"])
                        self.server.stats["dropped_spans"] = max(self.server.stats["dropped_spans"], total)
            else:
                raise ValueError("unexpected signal")
        except (ValueError, KeyError, TypeError, AssertionError):
            self.server.stats["errors"] += 1
            self.reply(400, {})
            return
        self.reply(200, {})


if __name__ == "__main__":
    with http.server.HTTPServer(("127.0.0.1", 0), Sink) as server:
        server.stats = empty()
        print(server.server_port, flush=True)
        server.serve_forever()
