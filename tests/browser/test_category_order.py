#!/usr/bin/env python3
"""Page of a subscriber in a browser: the categories dragged with the mouse, with a finger, moved with the keyboard.

Usage: python tests/browser/test_category_order.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps a picture of a category being dragged.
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

NAMES = [f"Topic {i:02}" for i in range(1, 25)] + ["Énergie & <b>climat"]


def write_data(data: Path) -> None:
    (data / "feeds.json").write_text(json.dumps({"categories": [
        {"name": n, "emoji": "📁", "feeds": [{"name": f"Feed {i}-{j}", "url": f"https://site{i}-{j}.example/feed"} for j in range(6)]}
        for i, n in enumerate(NAMES)]}), encoding="utf-8")
    path = data / "users" / "alice" / "profile.json"
    path.write_text(json.dumps({**json.loads(path.read_text(encoding="utf-8")), "categories": NAMES}), encoding="utf-8")


def scenario(page, base: str, data: Path, shots: str | None) -> None:
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    order = lambda: page.eval_on_selector_all("#feedsAccordion [name=category_order]", "l => l.map(x => x.value)")
    handle = lambda name: page.locator(f"#feedsAccordion .accordion-item[data-name='{name}'] .cat-handle")
    status = page.locator("#orderStatus")

    def centre(name: str) -> tuple[float, float]:
        box = handle(name).bounding_box()
        return box["x"] + box["width"] / 2, box["y"] + box["height"] / 2

    page.goto(base + "/users/alice")
    assert order() == NAMES and status.inner_text() == ""

    # Mouse, one place after the other then several at once, past an open category
    page.locator("#feedsAccordion .accordion-item[data-name='Topic 03'] .accordion-button").click()
    page.wait_for_timeout(500)
    handle("Topic 01").scroll_into_view_if_needed()
    x, y = centre("Topic 01")
    page.mouse.move(x, y)
    page.mouse.down()
    page.mouse.move(x, centre("Topic 02")[1] + 5, steps=4)
    assert order()[:2] == ["Topic 02", "Topic 01"]
    page.mouse.move(x, centre("Topic 05")[1] + 5, steps=3)
    if shots:
        page.screenshot(path=str(Path(shots) / "order-drag.png"))
    page.mouse.up()
    assert order()[:5] == ["Topic 02", "Topic 03", "Topic 04", "Topic 05", "Topic 01"], order()[:6]
    assert "« Topic 01 » : position 5 sur 25" in status.inner_text()
    page.mouse.move(x, 300)
    assert order()[4] == "Topic 01" and page.locator(".cat-dragged").count() == 0, "still dragged after the button is released"

    # Keyboard: the focus stays on the category
    last = handle("Énergie & <b>climat")
    last.focus()
    for _ in range(2):
        page.keyboard.press("ArrowUp")
    assert order()[-3:] == ["Énergie & <b>climat", "Topic 23", "Topic 24"]
    assert "« Énergie & <b>climat » : position 23" in status.inner_text()
    assert last.evaluate("e => e === document.activeElement")

    # Finger, on a phone: the page scrolls when it reaches the edge, not before
    page.set_viewport_size({"width": 375, "height": 700})
    assert page.evaluate("document.documentElement.scrollWidth") <= 375
    handle("Topic 02").evaluate("e => e.scrollIntoView({block: 'center', behavior: 'instant'})")
    page.wait_for_timeout(300)
    x, y = centre("Topic 02")
    cdp = page.context.new_cdp_session(page)
    touch = lambda kind, py=None: cdp.send("Input.dispatchTouchEvent", {"type": kind, "touchPoints": [] if py is None else [{"x": x, "y": py}]})
    before = page.evaluate("scrollY")
    touch("touchStart", y)
    for d in range(10, 61, 10):
        touch("touchMove", y + d)
    assert page.evaluate("scrollY") == before, "the page scrolls instead of moving the category"
    assert order()[0] == "Topic 03", order()[:3]
    if shots:
        page.screenshot(path=str(Path(shots) / "order-phone.png"))
    touch("touchMove", 690)
    page.wait_for_function("y => scrollY > y + 300", arg=before)
    touch("touchEnd")
    place = order().index("Topic 02")
    assert place > 6, place

    # Saved, shown again in this order
    expected = order()
    with page.expect_navigation():
        page.evaluate("document.querySelector('#feedsAccordion').closest('form').requestSubmit()")
    assert json.loads((data / "users/alice/profile.json").read_text(encoding="utf-8"))["category_order"] == expected
    assert order() == expected
    assert not errors, errors


def main() -> int:
    result = {"case": "category order", "status": "PASS"}
    with tempfile.TemporaryDirectory(prefix="mosaic-order-") as folder:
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
                    context = browser.new_context(extra_http_headers={"Authorization": AUTH}, viewport={"width": 1280, "height": 800}, has_touch=True)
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
