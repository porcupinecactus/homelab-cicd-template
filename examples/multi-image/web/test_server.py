import http.client
import tempfile
import threading
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

import server


class ApiStubHandler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        body = b'{"message":"hello from stub"}'
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args) -> None:
        return


class StubApiHandler(BaseHTTPRequestHandler):
    """Upstream stub whose status and body are set per test on the server instance."""

    def do_GET(self) -> None:
        body = self.server.stub_body
        self.send_response(self.server.stub_status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args) -> None:
        return


class ServerThread:
    """Context manager running an HTTPServer on an ephemeral port in a thread."""

    def __init__(self, handler: type[BaseHTTPRequestHandler]) -> None:
        self.httpd = HTTPServer(("127.0.0.1", 0), handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    @property
    def port(self) -> int:
        return self.httpd.server_address[1]

    def __enter__(self) -> "ServerThread":
        self.thread.start()
        return self

    def __exit__(self, *exc_info) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join()


class TestWebServer(unittest.TestCase):
    def test_page_shows_api_message(self) -> None:
        self.assertIn("hello from api", server.render_page("hello from api"))

    def test_page_escapes_message(self) -> None:
        self.assertNotIn("<script>", server.render_page("<script>"))

    def test_page_notes_unavailable_api(self) -> None:
        self.assertIn("API unavailable", server.render_page(None))

    def test_read_api_url_uses_baked_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            url_file = Path(directory) / "api_url.txt"
            url_file.write_text("http://example.internal:9000", encoding="utf-8")
            original = server.API_URL_FILE
            server.API_URL_FILE = url_file
            try:
                self.assertEqual(server.read_api_url(), "http://example.internal:9000")
            finally:
                server.API_URL_FILE = original

    def test_read_api_url_falls_back_to_default(self) -> None:
        original = server.API_URL_FILE
        server.API_URL_FILE = Path("/nonexistent/api_url.txt")
        try:
            self.assertEqual(server.read_api_url(), server.DEFAULT_API_URL)
        finally:
            server.API_URL_FILE = original

    def test_fetch_returns_none_for_unreachable_api(self) -> None:
        self.assertIsNone(server.fetch_api_message("http://127.0.0.1:1"))

    def test_fetch_rejects_non_http_scheme(self) -> None:
        self.assertIsNone(server.fetch_api_message("file:///etc/passwd"))

    def test_fetch_reads_message_from_api(self) -> None:
        httpd = HTTPServer(("127.0.0.1", 0), ApiStubHandler)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            url = f"http://127.0.0.1:{httpd.server_address[1]}"
            self.assertEqual(server.fetch_api_message(url), "hello from stub")
        finally:
            httpd.shutdown()
            httpd.server_close()
            thread.join()


    def test_fetch_returns_none_for_non_200_upstream(self) -> None:
        with ServerThread(StubApiHandler) as stub:
            stub.httpd.stub_status = 500
            stub.httpd.stub_body = b'{"message":"boom"}'
            self.assertIsNone(server.fetch_api_message(f"http://127.0.0.1:{stub.port}"))

    def test_fetch_returns_none_for_malformed_json(self) -> None:
        with ServerThread(StubApiHandler) as stub:
            stub.httpd.stub_status = 200
            stub.httpd.stub_body = b"not json"
            self.assertIsNone(server.fetch_api_message(f"http://127.0.0.1:{stub.port}"))


class TestHandlerEndToEnd(unittest.TestCase):
    def get(self, port: int, path: str) -> tuple[int, http.client.HTTPMessage, str]:
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        try:
            connection.request("GET", path)
            response = connection.getresponse()
            return response.status, response.headers, response.read().decode("utf-8")
        finally:
            connection.close()

    def test_healthz_returns_ok(self) -> None:
        with ServerThread(server.Handler) as web:
            status, _, body = self.get(web.port, "/healthz")
        self.assertEqual(status, 200)
        self.assertIn('"ok"', body)

    def test_root_shows_api_message(self) -> None:
        with ServerThread(server.Handler) as web, mock.patch.object(
            server, "fetch_api_message", return_value="hello from stub"
        ):
            status, _, body = self.get(web.port, "/")
        self.assertEqual(status, 200)
        self.assertIn("hello from stub", body)

    def test_root_notes_unavailable_api(self) -> None:
        with ServerThread(server.Handler) as web, mock.patch.object(
            server, "fetch_api_message", return_value=None
        ):
            status, _, body = self.get(web.port, "/")
        self.assertEqual(status, 200)
        self.assertIn("API unavailable", body)

    def test_unknown_path_returns_404(self) -> None:
        with ServerThread(server.Handler) as web:
            status, _, _ = self.get(web.port, "/nope")
        self.assertEqual(status, 404)

    def test_security_headers_present(self) -> None:
        with ServerThread(server.Handler) as web:
            for path in ("/healthz", "/nope"):
                _, headers, _ = self.get(web.port, path)
                for name, value in server.SECURITY_HEADERS.items():
                    self.assertEqual(headers.get_all(name), [value], f"{name} on {path}")


if __name__ == "__main__":
    unittest.main()
