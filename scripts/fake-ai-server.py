#!/usr/bin/env python3
"""Read-only local fixtures for AI Ampilo. No model or third-party dependency."""
import argparse
import json
import time
from http.server import BaseHTTPRequestHandler, HTTPServer


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.server.bearer and self.headers.get("Authorization") != "Bearer demo-key":
            self.send_error(401)
            return
        step = int(time.monotonic() - self.server.started)
        incoming, outgoing = 1200 + 5 * step, 300 + step
        mime = "application/json"
        if self.path == "/v1/models":
            data = {"data": [{"id": "demo"}]}
        elif self.path == "/usage.json":
            data = {"version": 1, "scope": "server", "models": [
                {"name": "demo", "input_tokens_total": incoming, "output_tokens_total": outgoing}
            ]}
        elif self.path == "/metrics":
            mime = "text/plain; version=0.0.4"
            data = (f'vllm:prompt_tokens_total{{model_name="demo"}} {incoming}\n'
                    f'vllm:generation_tokens_total{{model_name="demo"}} {outgoing}\n'
                    f'process_start_time_seconds {self.server.generation}\n')
        else:
            self.send_error(404)
            return
        body = (data if isinstance(data, str) else json.dumps(data)).encode()
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bearer", action="store_true", help="Require the example key demo-key")
    parser.add_argument("--port", type=int, default=8384)
    args = parser.parse_args()
    with HTTPServer(("127.0.0.1", args.port), Fixture) as server:
        server.started = time.monotonic()
        server.generation = time.time()
        server.bearer = args.bearer
        print(f"http://127.0.0.1:{server.server_port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
