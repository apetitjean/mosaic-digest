#!/usr/bin/env python3
"""Sign-in page in a browser: "Stay signed in" survives a restart of the browser, a session that ends in an open page.

Usage: python tests/browser/test_sign_in.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps pictures of the page.
"""
from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_rendering_isolation import PASSWORD, REPO, USERNAME, chromium_executable, free_port, prepare_data, wait_ready  # noqa: E402


def sign_in(page, remember: bool) -> None:
    page.fill("#l_user", USERNAME)
    page.fill("#l_pw", PASSWORD)
    page.locator("#l_remember").set_checked(remember)
    page.click("form[action='/login'] button[type=submit]")


def restarted(browser, context, **options):
    """A new browser with what the old one keeps on disk: cookies with a date, not those of the session."""
    state = context.storage_state()
    state["cookies"] = [c for c in state["cookies"] if c["expires"] != -1]
    context.close()
    return browser.new_context(storage_state=state, **options)


def scenario(browser, base: str, shots: str | None) -> None:
    options = {"viewport": {"width": 1280, "height": 800}, "locale": "fr-FR"}
    context = browser.new_context(**options)
    page = context.new_page()
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))

    # Sent to the page, which has nothing of the inside; the EN/FR switch comes back to it
    page.goto(base + "/users/alice")
    assert page.url == base + "/login?next=%2Fusers%2Falice", page.url
    assert "Rester connecté" in page.inner_text("form[action='/login']")
    page.click("a[href='/lang/en']")
    assert page.url == base + "/login?next=%2Fusers%2Falice" and "Stay signed in" in page.inner_text("body")
    page.click("a[href='/lang/fr']")
    if shots:
        page.screenshot(path=str(Path(shots) / "login.png"))

    # Wrong password: said in the page, the user name and the way back are kept
    page.fill("#l_user", USERNAME)
    page.fill("#l_pw", "wrong-password")
    page.click("form[action='/login'] button[type=submit]")
    assert page.locator(".alert-danger").count() == 1 and page.input_value("#l_user") == USERNAME
    if shots:
        page.set_viewport_size({"width": 390, "height": 760})
        page.screenshot(path=str(Path(shots) / "login-mobile.png"))
        page.set_viewport_size(options["viewport"])

    # Box not ticked: the browser forgets when it closes
    sign_in(page, remember=False)
    assert page.url == base + "/users/alice", page.url
    context = restarted(browser, context, **options)
    page = context.new_page()
    page.goto(base + "/")
    assert page.url == base + "/login", page.url

    # Box ticked: still signed in after a restart
    sign_in(page, remember=True)
    context = restarted(browser, context, **options)
    page = context.new_page()
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.goto(base + "/")
    assert page.url == base + "/", page.url

    # The session ends while a page is open: its script says so and the text typed stays
    other = context.new_page()
    other.goto(base + "/")
    page.goto(base + "/users/alice")
    page.fill("[name=profile_description]", "typed and not saved")
    if shots:
        other.screenshot(path=str(Path(shots) / "signed-in.png"))
    other.click("form[action='/logout'] button")
    assert other.url == base + "/login", other.url
    page.evaluate("fetch('/api/status')")
    page.locator(".toast-body", has_text="session").wait_for()
    assert page.url.startswith(base + "/users/alice")
    assert page.input_value("[name=profile_description]") == "typed and not saved"
    assert not errors, errors
    context.close()


def main() -> int:
    shots = os.environ.get("MOSAIC_TEST_SCREENSHOTS")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        data = prepare_data(root)
        port = free_port()
        base = f"http://127.0.0.1:{port}"
        env = {**os.environ, "MOSAIC_DATA_DIR": str(data), "MOSAIC_LOG_FILE": str(root / "newsletter.log")}
        server = subprocess.Popen([sys.executable, "-m", "uvicorn", "main:app", "--host", "127.0.0.1", "--port", str(port)],
                                  cwd=REPO / "ui", env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            wait_ready(server, base + "/")
            with sync_playwright() as p:
                browser = p.chromium.launch(executable_path=chromium_executable(), args=["--no-sandbox", "--disable-dev-shm-usage"])
                scenario(browser, base, shots)
                browser.close()
        finally:
            server.terminate()
            server.wait(timeout=10)
    print("PASS sign-in page")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
