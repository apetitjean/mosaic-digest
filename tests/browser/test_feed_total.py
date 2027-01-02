#!/usr/bin/env python3
"""Page of a subscriber in a browser: the total of the feeds and the estimated time follow the boxes ticked.

Usage: python tests/browser/test_feed_total.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps pictures of the total, on a computer and on a phone.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_rendering_isolation import AUTH, REPO, chromium_executable, free_port, prepare_data, wait_ready  # noqa: E402

sys.path.insert(0, str(REPO / "ui"))
import state_db  # noqa: E402

CATEGORIES = {"Topic A": 4, "Topic B": 3, "Topic C": 5}


def write_data(data: Path) -> None:
    (data / "feeds.json").write_text(json.dumps({"categories": [
        {"name": n, "emoji": "📁", "feeds": [{"name": f"{n} {j}", "url": f"https://{n[-1].lower()}{j}.example/feed"} for j in range(size)]}
        for n, size in CATEGORIES.items()]}), encoding="utf-8")
    path = data / "users" / "alice" / "profile.json"
    path.write_text(json.dumps({**json.loads(path.read_text(encoding="utf-8")), "categories": ["Topic A", "Topic B"], "delivery_time": "07:00"}), encoding="utf-8")


def add_runs(data: Path) -> None:
    """Three newsletters of 7 feeds: 60 s whatever the feeds, then 30, 60 and 45 s for each feed."""
    conn = state_db.connect(data)
    for day, per_feed in ((1, 30), (2, 60), (3, 45)):
        seconds = 60 + 7 * per_feed
        state_db.run_add(conn, {
            "user": "alice", "date": f"2026-12-0{day}", "variant": "default", "result": "sent",
            "started": f"2026-12-0{day}T06:00:00", "finished": f"2026-12-0{day}T06:{seconds // 60:02}:{seconds % 60:02}",
            "sources": {"rss": 7, "youtube": 0}, "times": {"scoring": 7 * per_feed, "summaries": 0, "total": seconds},
            "llm": [{"pass": "scoring", "provider": "ollama", "model": "small", "mode": "fast"}]}, 0)
    conn.close()


def scenario(page, base: str, data: Path, shots: str | None) -> None:
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    total, time = page.locator("#feedTotal"), page.locator("#timeEstimate")

    # Without history: the total and the sentence, no invented time
    page.goto(base + "/users/alice")
    assert total.inner_text() == "Flux : 7 sur 12 · Catégories : 2 sur 3", total.inner_text()
    assert not time.is_visible()
    assert "plus la génération est longue" in page.locator("#timeHelp").inner_text()

    add_runs(data)
    page.reload()
    assert "4 à 8 min" in time.inner_text(), time.inner_text()          # 60 + 7 x 30 = 270 s, 60 + 7 x 60 = 480 s
    assert "environ 8 min" in page.locator("#startTimeInfo").inner_text()   # the start time agrees with the range

    # One feed
    page.locator(".accordion-item[data-name='Topic A'] .accordion-button").click()
    page.locator("#feed-cat-1-1").uncheck()
    assert total.inner_text() == "Flux : 6 sur 12 · Catégories : 2 sur 3"
    assert "4 à 7 min" in time.inner_text(), time.inner_text()          # 240 s, 420 s

    # A category, then everything, then nothing
    page.locator(".accordion-item[data-name='Topic A'] .accordion-body a").nth(1).click()
    assert total.inner_text() == "Flux : 3 sur 12 · Catégories : 1 sur 3"
    page.locator("a[onclick^='setAllFeeds(true)']").click()
    assert total.inner_text() == "Flux : 12 sur 12 · Catégories : 3 sur 3"
    assert "7 à 13 min" in time.inner_text(), time.inner_text()         # 420 s, 780 s
    if shots:
        page.screenshot(path=str(Path(shots) / "total-computer.png"), full_page=True)
        page.set_viewport_size({"width": 375, "height": 700})
        page.locator("#feedTotal").evaluate("e => e.scrollIntoView({block: 'center', behavior: 'instant'})")
        page.screenshot(path=str(Path(shots) / "total-phone.png"))
    page.set_viewport_size({"width": 375, "height": 700})
    assert page.evaluate("document.documentElement.scrollWidth") <= 375
    page.locator("a[onclick^='setAllFeeds(false)']").click()
    assert total.inner_text() == "Flux : 0 sur 12 · Catégories : 0 sur 3"
    assert not time.is_visible()
    assert not errors, errors


def main() -> int:
    result = {"case": "feed total", "status": "PASS"}
    with tempfile.TemporaryDirectory(prefix="mosaic-total-") as folder:
        root = Path(folder)
        data = prepare_data(root)
        write_data(data)
        port = free_port()
        base = f"http://127.0.0.1:{port}"
        env = {**os.environ, "MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(root / "newsletter.log"), "UPDATE_CHECK": "false", "UI_LANGUAGE": "fr"}
        with (root / "uvicorn.log").open("w") as log:
            process = subprocess.Popen([sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                                       cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                wait_ready(process, base + "/")
                with sync_playwright() as playwright:
                    browser = playwright.chromium.launch(headless=True, executable_path=chromium_executable(),
                                                         args=["--no-sandbox", "--disable-dev-shm-usage"])
                    context = browser.new_context(extra_http_headers={"Authorization": AUTH}, viewport={"width": 1280, "height": 800})
                    context.add_cookies([{"name": "mosaic_lang", "value": "fr", "url": base}])
                    try:
                        page = context.new_page()
                        page.route("https://**/*", lambda route: route.abort())
                        scenario(page, base, data, os.environ.get("MOSAIC_TEST_SCREENSHOTS"))
                    except Exception as exc:
                        result.update(status="FAIL", error=repr(exc))
                    browser.close()
            finally:
                process.terminate()
                process.wait(timeout=10)
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 1 if result["status"] == "FAIL" else 0


if __name__ == "__main__":
    raise SystemExit(main())
