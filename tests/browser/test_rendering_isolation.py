#!/usr/bin/env python3
"""Browser regression tests for dynamic rendering and archive isolation.

Uses the real templates and Uvicorn app with temporary data and fictitious
credentials. Feed/API responses are local test doubles; no external service,
production data, account, or e-mail is used.

Usage: python tests/browser/test_rendering_isolation.py
Requires the UI requirements, Playwright, and its Chromium browser.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading

from fastapi.testclient import TestClient
from playwright.sync_api import sync_playwright

REPO = Path(__file__).resolve().parents[2]
USERNAME = "browser-test"
PASSWORD = "browser-test-password"
AUTH = "Basic " + base64.b64encode(f"{USERNAME}:{PASSWORD}".encode()).decode()
MARKUP = '<b class="remote-markup">remote text</b>'
BOOTSTRAP_STUB = r"""
window.__tooltipOptions = [];
window.bootstrap = {
  Toast: class { constructor(element) { this.element = element; } show() {} },
  Modal: class { constructor(element) { this.element = element; } show() {} hide() {}
    static getOrCreateInstance(element) { return new this(element); } },
  Tooltip: class { constructor(element, options) {
    this.element = element;
    window.__tooltipOptions.push({html: options && options.html, title: element.getAttribute('title')});
  } static getInstance() { return null; } },
  Offcanvas: class { constructor(element) { this.element = element; } show() {} }
};
"""
ARCHIVE_CSP = "sandbox; default-src 'none'; img-src https: http: data:; style-src 'unsafe-inline'; font-src https: http: data:; base-uri 'none'; form-action 'none'"


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def chromium_executable() -> str | None:
    configured = os.environ.get("MOSAIC_TEST_CHROMIUM")
    if configured:
        return configured
    candidates = (Path("/usr/bin/chromium"), Path("/usr/bin/chromium-browser"), Path("/usr/bin/google-chrome"))
    return next((str(path) for path in candidates if path.is_file()), None)


def wait_ready(process: subprocess.Popen, url: str) -> None:
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"Uvicorn exited early with code {process.returncode}")
        request = urllib.request.Request(url, headers={"Authorization": AUTH})
        try:
            with urllib.request.urlopen(request, timeout=1) as response:
                if response.status == 200:
                    return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError("Uvicorn did not become ready within 30 seconds")


def prepare_data(root: Path) -> Path:
    data = root / "data"
    (data / "users" / "alice").mkdir(parents=True)
    (data / "archives" / "alice").mkdir(parents=True)
    shutil.copytree(REPO / "prompts", data / "prompts")
    feeds = {"categories": [{"name": "Test", "emoji": "📁", "feeds": [{
        "name": "Local feed", "url": "https://example.test/feed?name=Alice's", "language": "en",
    }]}]}
    (data / "feeds.json").write_text(json.dumps(feeds), encoding="utf-8")
    (data / ".env").write_text(
        f"UI_USERNAME={USERNAME}\nUI_PASSWORD={PASSWORD}\nSETUP_COMPLETED=true\nUPDATE_CHECK=false\n",
        encoding="utf-8",
    )
    (data / "users" / "alice" / "profile.json").write_text(json.dumps({
        "name": "Alice", "email": "alice@example.test", "enabled": True, "categories": ["Test"],
    }), encoding="utf-8")
    (data / "archives" / "alice" / "2026-12-20.html").write_text(
        "<!doctype html><html><head><style>body { color: rgb(1, 2, 3); }</style></head>"
        "<body><p>Ordinary archive</p><script>document.body.dataset.archiveScript='executed'</script>"
        "<a href=\"https://example.test/article\">Article</a></body></html>",
        encoding="utf-8",
    )
    timestamp = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    (root / "newsletter.log").write_text(
        f"{timestamp} [WARN] Fetch error [RSS] Local feed: {MARKUP}\n"
        f"{timestamp} [INFO] ordinary <b class=\"remote-markup\">log text</b>\n",
        encoding="utf-8",
    )
    return data


def json_route(page, pattern: str, payload: dict) -> None:
    page.route(pattern, lambda route: route.fulfill(
        status=200, content_type="application/json", body=json.dumps(payload),
    ))


def run_browser_checks(base: str, data: Path, log_path: Path) -> list[dict]:
    results: list[dict] = []

    def check(name: str, function) -> None:
        try:
            detail = function()
            results.append({"case": name, "status": "PASS", "result": detail})
        except Exception as exc:
            results.append({"case": name, "status": "FAIL", "error": str(exc)})

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(
            headless=True, executable_path=chromium_executable(),
            args=["--no-sandbox", "--disable-dev-shm-usage"],
        )
        context = browser.new_context(extra_http_headers={"Authorization": AUTH})
        page = context.new_page()
        page.add_init_script(BOOTSTRAP_STUB)
        page.route("**/static/bootstrap-*/**", lambda route: route.fulfill(
            status=200, content_type="application/javascript", body="",
        ))

        def feed_markup() -> dict:
            json_route(page, "**/feeds/detect", {"ok": True, "feeds": [{
                "url": "https://example.test/feed", "name": MARKUP, "language": "en",
            }]})
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            page.locator("#feedUrl").evaluate("el => el.value = 'https://example.test/'")
            page.evaluate("detectFeed()")
            result = page.evaluate("""() => ({
                injected: document.querySelectorAll('#detectResult .remote-markup').length,
                text: document.getElementById('detectResult').textContent,
                name: document.getElementById('feedName').value
            })""")
            assert result["injected"] == 0, result
            assert MARKUP in result["text"], result
            assert result["name"] == MARKUP, result
            return result

        check("feed_title_remains_text", feed_markup)

        def feed_choice() -> dict:
            name = 'Second " feed <b class="remote-markup">markup</b>'
            url = "https://example.test/feed?a=1&b=2"
            json_route(page, "**/feeds/detect", {"ok": True, "feeds": [
                {"url": url, "name": name, "language": "fr"},
                {"url": "https://example.test/other", "name": "Other", "language": "en"},
            ]})
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            page.locator("#feedUrl").evaluate("el => el.value = 'https://example.test/'")
            page.evaluate("detectFeed()")
            injected = page.locator("#detectResult .remote-markup").count()
            assert injected == 0, {"injected": injected}
            page.locator("#detectResult a").first.click()
            result = page.evaluate("""() => ({
                url: document.getElementById('feedUrl').value,
                name: document.getElementById('feedName').value,
                language: document.getElementById('feedLanguage').value
            })""")
            assert result == {"url": url, "name": name, "language": "fr"}, result
            return result

        check("feed_choice_preserves_text_and_values", feed_choice)

        def feed_error() -> dict:
            json_route(page, "**/feeds/detect", {"ok": False, "error": MARKUP})
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            page.locator("#feedUrl").evaluate("el => el.value = 'https://example.test/'")
            page.evaluate("detectFeed()")
            result = page.evaluate("""() => ({
                injected: document.querySelectorAll('#detectResult .remote-markup').length,
                text: document.getElementById('detectResult').textContent
            })""")
            assert result["injected"] == 0 and MARKUP in result["text"], result
            return result

        check("feed_error_remains_text", feed_error)

        def youtube_result() -> dict:
            url = "https://www.youtube.com/feeds/videos.xml?channel_id=UC123"
            json_route(page, "**/feeds/youtube-info", {"ok": True, "name": MARKUP, "rss_url": url})
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            page.locator("#ytUrl").evaluate("el => el.value = 'UC123'")
            page.evaluate("ytDetect()")
            result = page.evaluate("""() => ({
                injected: document.querySelectorAll('#ytResult .remote-markup').length,
                text: document.getElementById('ytResult').textContent,
                name: document.getElementById('ytName').value,
                url: document.getElementById('ytRssUrl').value,
                enabled: !document.getElementById('ytSubmitBtn').disabled
            })""")
            assert result["injected"] == 0 and MARKUP in result["text"], result
            assert result["name"] == MARKUP and result["url"] == url and result["enabled"], result
            return result

        check("youtube_result_remains_text", youtube_result)

        def feed_test_button() -> dict:
            captured = []
            errors = []
            page.on("pageerror", lambda exc: errors.append(str(exc)))
            page.route("**/feeds/test", lambda route: (
                captured.append(route.request.post_data_json),
                route.fulfill(status=200, content_type="application/json", body='{"ok":true,"titles":[]}'),
            ))
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            page.locator(".cat-toggle").first.click()
            page.locator(".feed-details").first.click()
            button = page.get_by_role("button", name="Test", exact=True).first
            button.click()
            page.wait_for_timeout(300)
            result = {"requests": captured, "browserErrors": errors}
            assert captured == [{"url": "https://example.test/feed?name=Alice's"}], result
            assert not errors, result
            return result

        check("feed_test_button_preserves_url", feed_test_button)

        def health_tooltip() -> dict:
            page.goto(base + "/feeds", wait_until="domcontentloaded")
            result = page.evaluate("""() => ({
                htmlAttribute: document.querySelector('[data-bs-toggle="tooltip"]').getAttribute('data-bs-html'),
                options: window.__tooltipOptions
            })""")
            assert result["htmlAttribute"] != "true", result
            assert all(option["html"] is not True for option in result["options"]), result
            return result

        check("feed_health_tooltip_is_not_html", health_tooltip)

        def archive_isolation() -> dict:
            response = page.goto(base + "/users/alice/archives/2026-12-20.html", wait_until="domcontentloaded")
            headers = response.headers
            result = page.evaluate("""() => ({
                text: document.body.innerText,
                script: document.body.dataset.archiveScript || null,
                color: getComputedStyle(document.body).color,
                link: document.querySelector('a').href
            })""")
            assert result["script"] is None, {"headers": headers, "rendering": result}
            assert headers.get("content-security-policy") == ARCHIVE_CSP, headers
            assert headers.get("x-content-type-options") == "nosniff", headers
            assert headers.get("referrer-policy") == "no-referrer", headers
            assert "Ordinary archive" in result["text"], result
            assert result["color"] == "rgb(1, 2, 3)", result
            assert result["link"] == "https://example.test/article", result
            return {"headers": headers, "rendering": result}

        check("archive_isolated_but_readable", archive_isolation)

        # The archive check above may intentionally leave a sandboxed document;
        # use a fresh page so later controls never inherit that document state.
        page.close()
        page = context.new_page()
        page.add_init_script(BOOTSTRAP_STUB)
        page.route("**/static/bootstrap-*/**", lambda route: route.fulfill(
            status=200, content_type="application/javascript", body="",
        ))

        def log_text() -> dict:
            page.goto(base + "/logs", wait_until="domcontentloaded")
            page.wait_for_timeout(500)
            result = page.evaluate("""() => ({
                injected: document.querySelectorAll('#log-output .remote-markup').length,
                text: document.getElementById('log-output').textContent
            })""")
            assert result["injected"] == 0, result
            assert '<b class="remote-markup">log text</b>' in result["text"], result
            return result

        check("log_markup_remains_text_control", log_text)

        def tracking_detail() -> dict:
            sys.path.insert(0, str(REPO / "ui"))
            os.environ["MOSAIC_DATA_DIR"] = str(data)
            os.environ["MOSAIC_LOG_FILE"] = str(log_path)
            os.environ["UPDATE_CHECK"] = "false"
            import main
            import open_tracking
            today = dt.date.today().isoformat()
            open_tracking.all_opens = lambda days=30: {"alice": {today: {
                "count": 1, "first": "10:00 UTC", "times": [MARKUP],
            }}}
            previous_directory = Path.cwd()
            try:
                os.chdir(REPO / "ui")
                with TestClient(main.app) as client:
                    response = client.get("/tracking", headers={"Authorization": AUTH})
                    assert response.status_code == 200, response.text
            finally:
                os.chdir(previous_directory)
            class TrackingHandler(BaseHTTPRequestHandler):
                def do_GET(self):
                    body = response.text.encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def log_message(self, fmt, *args):
                    pass

            tracking_server = ThreadingHTTPServer(("127.0.0.1", 0), TrackingHandler)
            threading.Thread(target=tracking_server.serve_forever, daemon=True).start()
            tracking_page = context.new_page()
            tracking_page.add_init_script(BOOTSTRAP_STUB)
            tracking_page.route("**/static/bootstrap-*/**", lambda route: route.fulfill(
                status=200, content_type="application/javascript", body="",
            ))
            tracking_page.goto(f"http://127.0.0.1:{tracking_server.server_port}/tracking", wait_until="domcontentloaded")
            cell = tracking_page.locator(".hc.has-data").first
            cell.evaluate("el => el.click()")
            tracking_page.wait_for_timeout(100)
            result = tracking_page.evaluate("""() => ({
                injected: document.querySelectorAll('#detailBody .remote-markup').length,
                text: document.getElementById('detailBody').textContent
            })""")
            assert result["injected"] == 0 and MARKUP in result["text"], result
            tracking_page.close()
            tracking_server.shutdown()
            tracking_server.server_close()
            return result

        check("tracking_detail_remains_text", tracking_detail)
        browser.close()
    return results


def main() -> int:
    port = free_port()
    base = f"http://127.0.0.1:{port}"
    with tempfile.TemporaryDirectory(prefix="mosaic-rendering-browser-") as temporary:
        root = Path(temporary)
        data = prepare_data(root)
        log_path = root / "newsletter.log"
        env = os.environ.copy()
        env.update({"MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(log_path), "UPDATE_CHECK": "false"})
        uvicorn_log = root / "uvicorn.log"
        with uvicorn_log.open("w") as log:
            process = subprocess.Popen(
                [sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT,
            )
            try:
                wait_ready(process, base + "/feeds")
                results = run_browser_checks(base, data, log_path)
            except Exception:
                print(uvicorn_log.read_text(errors="replace"), file=sys.stderr)
                raise
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
    failed = [result for result in results if result["status"] == "FAIL"]
    print(json.dumps({"status": "PASS" if not failed else "FAIL", "checks": results}, ensure_ascii=False, indent=2))
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
