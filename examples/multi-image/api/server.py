"""Multi-image example: API service.

Serves `GET /healthz` and `GET /api/hello` as JSON; anything else is a 404.
"""

from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os

APP_VERSION = os.environ.get("APP_VERSION", "0.1.0-dev")
HOST = os.environ.get("HOST", "0.0.0.0")  # nosemgrep
PORT = int(os.environ.get("PORT", "8000"))

SECURITY_HEADERS = {
    "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
}


def build_hello_payload() -> dict:
    return {"message": "hello from api", "version": APP_VERSION}


def build_health_payload() -> dict:
    return {"status": "ok"}


class Handler(BaseHTTPRequestHandler):
    def version_string(self) -> str:
        return "MultiImageApi"

    def _send_json(self, status_code: int, payload: dict) -> None:
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        for header, value in SECURITY_HEADERS.items():
            self.send_header(header, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self._send_json(200, build_health_payload())
            return
        if self.path == "/api/hello":
            self._send_json(200, build_hello_payload())
            return
        self._send_json(404, {"error": "not_found"})

    def log_message(self, format: str, *args) -> None:
        print(f"api {self.address_string()} - {format % args}", flush=True)


def main() -> None:
    server = HTTPServer((HOST, PORT), Handler)
    print(f"Starting api ({APP_VERSION}) on :{PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
