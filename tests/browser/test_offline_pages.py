#!/usr/bin/env python3
"""Every page of the interface in a browser that reaches nothing but Mosaic (issue #61).

The real Uvicorn server and the real Bootstrap files, temporary data, no external service. Any request to another
host is refused and counted: there must be none, and the layout, the menus and the dialogs must work.

Usage: python tests/browser/test_offline_pages.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps a picture of each page.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from urllib.parse import urlparse

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_rendering_isolation import AUTH, REPO, chromium_executable, free_port, prepare_data, wait_ready  # noqa: E402

PAGES = ("/", "/feeds", "/settings", "/logs", "/tracking", "/stats", "/feedback", "/users/new", "/users/alice",
         "/feeds/import-youtube", "/feeds/catalog", "/setup")


def check_page(page, base: str, path: str, shots: str | None) -> dict:
    remote, errors = [], []

    def route(r):
        if urlparse(r.request.url).hostname == "127.0.0.1" or r.request.url.startswith("data:"):
            r.continue_()
        else:
            remote.append(r.request.url)
            r.abort()

    page.route("**/*", route)
    page.on("pageerror", lambda e: errors.append(str(e)))
    response = page.goto(base + path, wait_until="load")
    assert response.status == 200, (path, response.status)
    state = page.evaluate("""() => ({
        bootstrap: typeof window.bootstrap === 'object' && window.bootstrap.Modal.VERSION,
        navbar: getComputedStyle(document.querySelector('.navbar')).backgroundColor,
        modal: getComputedStyle(document.getElementById('confirmModal')).display
    })""")
    assert state == {"bootstrap": "5.3.3", "navbar": "rgb(33, 37, 41)", "modal": "none"}, (path, state)
    if shots:
        page.screenshot(path=str(Path(shots) / f"page{path.replace('/', '-')}.png"))
    # The dialogs and the messages need the script of Bootstrap
    page.evaluate("""() => {
        document.getElementById('confirmModal').addEventListener('shown.bs.modal', () => { window.opened = true; }, { once: true });
        confirmThen('Offline question', () => { window.confirmed = true; });
    }""")
    page.wait_for_function("window.opened === true")   # Bootstrap ignores a closing asked during the opening
    page.locator("#confirmOk").click()
    page.wait_for_function("window.confirmed === true")
    page.locator("#confirmModal").wait_for(state="hidden")
    page.evaluate("showToast('Offline message')")
    page.locator("#toastContainer .toast.show").first.wait_for(state="visible")
    assert not remote, (path, remote)
    assert not errors, (path, errors)
    return {"case": path, "status": "PASS"}


def main() -> int:
    shots = os.environ.get("MOSAIC_TEST_SCREENSHOTS")
    results = []
    with tempfile.TemporaryDirectory(prefix="mosaic-offline-") as folder:
        root = Path(folder)
        data = prepare_data(root)
        port = free_port()
        base = f"http://127.0.0.1:{port}"
        env = {**os.environ, "MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(root / "newsletter.log"),
               "UPDATE_CHECK": "false", "FEED_CATALOG_URL": "http://127.0.0.1:9/none.json"}
        with (root / "uvicorn.log").open("w") as log:
            process = subprocess.Popen([sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                                       cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                wait_ready(process, base + "/")
                with sync_playwright() as playwright:
                    browser = playwright.chromium.launch(headless=True, executable_path=chromium_executable(),
                                                         args=["--no-sandbox", "--disable-dev-shm-usage"])
                    context = browser.new_context(extra_http_headers={"Authorization": AUTH},
                                                  viewport={"width": 1280, "height": 900})
                    for path in PAGES:
                        page = context.new_page()
                        try:
                            results.append(check_page(page, base, path, shots))
                        except Exception as exc:
                            results.append({"case": path, "status": "FAIL", "error": str(exc)})
                        page.close()
                    browser.close()
            finally:
                process.terminate()
                process.wait(timeout=10)
    print(json.dumps(results, indent=2, ensure_ascii=False))
    return 1 if any(r["status"] == "FAIL" for r in results) else 0


if __name__ == "__main__":
    raise SystemExit(main())
