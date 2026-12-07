"""Multi-image example: web front end.

Serves `GET /healthz` and an HTML page on `GET /` that fetches
`<api_url>/api/hello` server-side. The API URL is baked into
`api_url.txt` at image build time from the `API_INTERNAL_URL` build arg.
"""

from html import escape
from http.server import BaseHTTPRequestHandler, HTTPServer
import http.client
import json
import os
from pathlib import Path
from urllib.parse import urlsplit

API_URL_FILE = Path(os.environ.get("API_URL_FILE", Path(__file__).with_name("api_url.txt")))
DEFAULT_API_URL = "http://api:8000"
HOST = os.environ.get("HOST", "0.0.0.0")  # nosemgrep
PORT = int(os.environ.get("PORT", "8080"))
API_TIMEOUT_SECONDS = 2

SECURITY_HEADERS = {
    "Content-Security-Policy": (
        "default-src 'self'; object-src 'none'; frame-ancestors 'none'; "
        "base-uri 'self'; form-action 'self'"
    ),
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Cache-Control": "no-store",
}


def read_api_url() -> str:
    try:
        return API_URL_FILE.read_text(encoding="utf-8").strip() or DEFAULT_API_URL
    except OSError:
        return DEFAULT_API_URL


def fetch_api_message(api_url: str) -> str | None:
    """Return the API's hello message, or None when the API is unreachable or malformed."""
    parts = urlsplit(api_url)
    if parts.scheme != "http" or not parts.hostname:
        return None
    connection = http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=API_TIMEOUT_SECONDS)
    try:
        connection.request("GET", "/api/hello")
        response = connection.getresponse()
        if response.status != 200:
            return None
        message = json.loads(response.read()).get("message")
        return message if isinstance(message, str) else None
    except (OSError, http.client.HTTPException, ValueError, AttributeError):
        return None
    finally:
        connection.close()


def render_page(message: str | None) -> str:
    note = escape(message) if message is not None else "API unavailable"
    return (
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
        "<title>Multi-image example</title></head><body>"
        "<h1>Multi-image example</h1>"
        f"<p id=\"api-message\">{note}</p>"
        "</body></html>"
    )


class Handler(BaseHTTPRequestHandler):
    def version_string(self) -> str:
        return "MultiImageWeb"

    def _send(self, status_code: int, content_type: str, body: bytes) -> None:
        self.send_response(status_code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for header, value in SECURITY_HEADERS.items():
            self.send_header(header, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self._send(200, "application/json; charset=utf-8", b'{"status":"ok"}')
            return
        if self.path == "/":
            page = render_page(fetch_api_message(read_api_url()))
            self._send(200, "text/html; charset=utf-8", page.encode("utf-8"))
            return
        self._send(404, "application/json; charset=utf-8", b'{"error":"not_found"}')

    def log_message(self, format: str, *args) -> None:
        print(f"web {self.address_string()} - {format % args}", flush=True)


def main() -> None:
    server = HTTPServer((HOST, PORT), Handler)
    print(f"Starting web on :{PORT} (api: {read_api_url()})", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
