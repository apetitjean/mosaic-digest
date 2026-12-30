#!/usr/bin/env python3
"""Feed catalogue in a browser (issue #8): search, reading of a topic, import. Both servers are local.

Usage: python tests/browser/test_feed_catalog.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps a picture of the pages.
"""
from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_rendering_isolation import AUTH, REPO, chromium_executable, free_port, prepare_data, wait_ready  # noqa: E402

FEEDS = 14   # more than one batch
MARKUP = "<img src=x onerror=window.injected=1>"
dead_answers = {"ok": False}


class Sites(BaseHTTPRequestHandler):
    def do_GET(self):
        base = f"http://127.0.0.1:{self.server.server_port}"
        status, body = 200, ""
        if self.path == "/kagi.json":
            body = json.dumps({
                "Energy": {"source_language": "en", "display_names": {"fr": "Énergie"}, "feeds": [f"{base}/feed/{i}" for i in range(FEEDS)]},
                "France": {"category_type": "topic", "source_language": "fr", "display_names": {}, "feeds": ["https://french.example/feed"]},
                "Fußball": {"source_language": "de", "display_names": {}, "feeds": ["https://german.example/feed"]},
            })
        elif self.path == "/feed/13" and not dead_answers["ok"]:
            status = 404
        else:
            title = MARKUP.replace("<", "&lt;") if self.path == "/feed/0" else f"Site {self.path[6:]}"
            body = f'<?xml version="1.0"?><rss version="2.0"><channel><title>{title}</title><language>fr</language><item><title>{title}</title><link>{base}/a</link></item></channel></rss>'
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def scenario(page, base: str, data: Path, shots: str | None) -> None:
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))

    def picture(name: str) -> None:
        if shots:
            page.screenshot(path=str(Path(shots) / f"catalog-{name}.png"))

    page.goto(base + "/feeds")
    page.get_by_role("link", name="Parcourir le catalogue").click()
    topics = page.locator("#kagiTopics .topic:not(.d-none)")
    assert topics.count() == 2
    places = page.locator("#kagiPlaces")
    assert not places.get_by_role("link", name="France").is_visible() and places.is_visible()   # folded, below the topics
    page.locator("#topicSearch").fill("fran")   # found by the search, which unfolds them
    places.get_by_role("link", name="France").wait_for(state="visible")
    assert topics.count() == 0
    page.locator("#topicSearch").fill("energie")   # without the accent
    assert topics.count() == 1 and not places.is_visible()
    page.locator("#topicSearch").fill("")
    page.locator("#topicLanguage").select_option("de")
    assert "Fußball" in topics.first.inner_text()
    page.locator("#topicLanguage").select_option("")
    picture("topics")
    page.locator("#kagiTopics").get_by_role("link", name="Énergie").click()

    page.wait_for_function(f"document.getElementById('progress').textContent.startsWith('{FEEDS} ')")
    rows = page.locator(".feed-row")
    assert rows.nth(0).locator(".feed-name").inner_text() == MARKUP
    assert page.evaluate("window.injected") is None and rows.locator("img").count() == 0
    dead = rows.nth(13)
    assert dead.locator(".row-check").is_disabled() and "404" in dead.inner_text()
    dead_answers["ok"] = True
    dead.get_by_role("button", name="Réessayer").click()
    page.wait_for_function("!document.querySelectorAll('.row-check')[13].disabled")

    button = page.locator("#importBtn")
    assert button.is_disabled()
    assert page.locator("#newCategory").input_value() == "Énergie"   # in the language of the interface
    rows.nth(1).locator(".row-check").check()
    rows.nth(13).locator(".row-check").check()
    picture("topic")
    for width in (375, 1280):
        page.set_viewport_size({"width": width, "height": 800})
        assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth"), f"the page is wider than {width} px"
        if width == 375:
            picture("topic-phone")
    button.click()
    page.wait_for_url("**/feeds")
    page.locator("#toastContainer .toast.show", has_text="2 source(s)").wait_for(state="visible")
    category = next(c for c in json.loads((data / "feeds.json").read_text())["categories"] if c["name"] == "Énergie")
    assert [f["name"] for f in category["feeds"]] == ["Site 1", "Site 13"], category
    assert all(f["origin"] == "kagi" and f["language"] == "fr" for f in category["feeds"]), category

    page.goto(base + "/feeds/catalog?source=kagi&topic=Energy")
    page.wait_for_function(f"document.getElementById('progress').textContent.startsWith('{FEEDS} ')")
    assert page.locator(".row-check").nth(1).is_disabled()
    page.locator("#selectAll").check()
    assert page.locator(".row-check:checked").count() == FEEDS - 2
    assert not errors, errors


def main() -> int:
    sites = ThreadingHTTPServer(("127.0.0.1", 0), Sites)
    threading.Thread(target=sites.serve_forever, daemon=True).start()
    result = {"case": "feed catalogue", "status": "PASS"}
    with tempfile.TemporaryDirectory(prefix="mosaic-catalog-") as folder:
        root = Path(folder)
        data = prepare_data(root)
        shutil.copyfile(REPO / "feeds.catalog.json", data / "feeds.catalog.json")
        port = free_port()
        base = f"http://127.0.0.1:{port}"
        env = {**os.environ, "MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(root / "newsletter.log"), "UPDATE_CHECK": "false",
               "UI_LANGUAGE": "fr", "FEED_CATALOG_URL": f"http://127.0.0.1:{sites.server_port}/kagi.json"}
        with (root / "uvicorn.log").open("w") as log:
            process = subprocess.Popen([sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                                       cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                wait_ready(process, base + "/")
                with sync_playwright() as playwright:
                    browser = playwright.chromium.launch(headless=True, executable_path=chromium_executable(),
                                                         args=["--no-sandbox", "--disable-dev-shm-usage"])
                    context = browser.new_context(extra_http_headers={"Authorization": AUTH}, viewport={"width": 1280, "height": 900})
                    context.add_cookies([{"name": "mosaic_lang", "value": "fr", "url": base}])
                    try:
                        scenario(context.new_page(), base, data, os.environ.get("MOSAIC_TEST_SCREENSHOTS"))
                    except Exception as exc:
                        result.update(status="FAIL", error=str(exc))
                    browser.close()
            finally:
                process.terminate()
                process.wait(timeout=10)
                sites.shutdown()
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 1 if result["status"] == "FAIL" else 0


if __name__ == "__main__":
    raise SystemExit(main())
