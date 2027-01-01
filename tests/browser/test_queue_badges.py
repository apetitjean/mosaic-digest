#!/usr/bin/env python3
"""Browser test of the queue and start time: dashboard badges (running, place in the queue) and the start time
of the page of a subscriber, worked out from the past generations.

Usage: python tests/browser/test_queue_badges.py
Requires the UI requirements, Playwright, and its Chromium browser. No external service is used.
"""
from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_toast_rendering import REPO, chromium_executable, free_port, wait_ready  # noqa: E402

sys.path.insert(0, str(REPO / "ui"))
import state_db  # noqa: E402

BADGES = """() => Object.fromEntries([...document.querySelectorAll('.gen-status')]
    .map(e => [e.dataset.user, e.textContent]))"""


def fill(data: Path) -> None:
    shutil.copytree(REPO / "prompts", data / "prompts")
    shutil.copyfile(REPO / "feeds.example.json", data / "feeds.json")
    shutil.copyfile(REPO / ".env.example", data / ".env")
    for name in ("ann", "ben", "cat", "dan"):
        folder = data / "users" / name
        folder.mkdir(parents=True)
        (folder / "profile.json").write_text(json.dumps(
            {"name": name.capitalize(), "email": f"{name}@example.com", "delivery_time": "07:00"}))
    conn = state_db.connect(data)
    state_db.run_add(conn, {"user": "ann", "date": "2026-12-12", "started": "2026-12-12T06:00:00",
                            "finished": "2026-12-12T06:08:00", "result": "sent"})
    state_db.queue_set(conn, {
        "queue": [{"user": "cat", "type": "daily", "due": "", "manual": True},
                  {"user": "ben", "type": "digest", "due": "2026-12-13 07:00", "manual": False}],
        "running": {"user": "ann", "type": "daily", "due": "", "manual": True},
        "running_since": "2026-12-13T06:00:00", "scheduled": {}})
    conn.close()


def main() -> int:
    port = free_port()
    base = f"http://127.0.0.1:{port}"
    with tempfile.TemporaryDirectory(prefix="mosaic-queue-browser-") as temporary:
        data = Path(temporary) / "data"
        data.mkdir()
        fill(data)
        env = os.environ.copy()
        env.update({"MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(Path(temporary) / "newsletter.log"),
                    "UPDATE_CHECK": "false", "UI_USERNAME": "test", "UI_PASSWORD": "queue-test",
                    "UI_PASSWORD_HASH": "", "UI_PASSWORD_FILE": ""})
        log_path = Path(temporary) / "uvicorn.log"
        with log_path.open("w") as log:
            process = subprocess.Popen(
                [sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                wait_ready(process, base + "/static/bootstrap-5.3.3/bootstrap.bundle.min.js")
                with sync_playwright() as playwright:
                    browser = playwright.chromium.launch(
                        headless=True, executable_path=chromium_executable(),
                        args=["--no-sandbox", "--disable-dev-shm-usage"])
                    page = browser.new_context(
                        extra_http_headers={"Authorization": "Basic " + base64.b64encode(b"test:queue-test").decode()},
                        locale="en-US").new_page()
                    page.goto(base + "/", wait_until="networkidle")
                    badges = page.evaluate(BADGES)
                    assert badges == {"ann": "Running", "ben": "Queue #2", "cat": "Queue #1", "dan": ""}, badges

                    page.goto(base + "/users/ann", wait_until="domcontentloaded")
                    info = page.locator("#startTimeInfo")
                    text = " ".join(info.inner_text().split())
                    assert "06:47" in text and "about 8 min" in text, text
                    for value, expected in (("09:30", "09:17"), ("00:05", "00:00")):
                        page.locator("#deliveryTimeInput").fill(value)
                        text = info.inner_text()
                        assert expected in text and "about 8 min" in text, text
                    page.locator("#deliveryTimeInput").fill("")
                    assert "No automatic generation" in info.inner_text(), info.inner_text()
                    browser.close()
            except Exception:
                print(log_path.read_text(errors="replace"), file=sys.stderr)
                raise
            finally:
                process.terminate()
                process.wait(timeout=10)
    print(json.dumps({"status": "PASS", "badges": badges}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
