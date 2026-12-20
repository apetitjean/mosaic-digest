#!/usr/bin/env python3
"""Browser regression test for toast message rendering.

Starts the real Uvicorn application on an ephemeral local port with a temporary
data directory. No account, external service, production data, or e-mail is used.
The external Bootstrap script is replaced with a small local test double so the
check is deterministic and does not need network access.

Usage: python tests/browser/test_toast_rendering.py
Requires the UI requirements, Playwright, and its Chromium browser.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request

from playwright.sync_api import sync_playwright

REPO = Path(__file__).resolve().parents[2]
BOOTSTRAP_STUB = """
window.bootstrap = {
  Toast: class { constructor(element) { this.element = element; } show() {} },
  Modal: class { constructor(element) { this.element = element; } show() {} hide() {} }
};
"""


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def chromium_executable() -> str | None:
    configured = os.environ.get("MOSAIC_TEST_CHROMIUM")
    if configured:
        return configured
    candidates = (
        Path("/usr/bin/chromium"),
        Path("/usr/bin/chromium-browser"),
        Path("/usr/bin/google-chrome"),
    )
    return next((str(path) for path in candidates if path.is_file()), None)


def wait_ready(process: subprocess.Popen, url: str) -> None:
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"Uvicorn exited early with code {process.returncode}")
        try:
            with urllib.request.urlopen(url, timeout=1) as response:
                if response.status == 200:
                    return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError("Uvicorn did not become ready within 30 seconds")


def open_toast(page, base: str, message: str, kind: str = "info") -> None:
    query = urllib.parse.urlencode({"toast": message, "toast_type": kind})
    page.goto(f"{base}/welcome?{query}", wait_until="domcontentloaded")
    page.wait_for_selector("#toastContainer .toast-body")


def set_language(page, base: str, language: str) -> None:
    page.context.add_cookies([{
        "name": "mosaic_lang", "value": language,
        "url": base, "httpOnly": False, "sameSite": "Lax",
    }])


def main() -> int:
    port = free_port()
    base = f"http://127.0.0.1:{port}"
    results = []
    with tempfile.TemporaryDirectory(prefix="mosaic-toast-browser-") as temporary:
        data = Path(temporary) / "data"
        data.mkdir()
        shutil.copytree(REPO / "prompts", data / "prompts")
        shutil.copyfile(REPO / "feeds.example.json", data / "feeds.json")
        shutil.copyfile(REPO / ".env.example", data / ".env")
        env = os.environ.copy()
        env.update({
            "MOSAIC_DATA_DIR": str(data),
            "MOSAIC_LOG_FILE": str(Path(temporary) / "newsletter.log"),
            "UPDATE_CHECK": "false",
            "UI_USERNAME": "",
            "UI_PASSWORD": "",
            "UI_PASSWORD_HASH": "",
            "UI_PASSWORD_FILE": "",
        })
        log_path = Path(temporary) / "uvicorn.log"
        with log_path.open("w") as log:
            process = subprocess.Popen(
                [sys.executable, "-m", "uvicorn", "main:app",
                 "--host", "127.0.0.1", "--port", str(port)],
                cwd=REPO / "ui", env=env, stdout=log, stderr=subprocess.STDOUT,
            )
            try:
                wait_ready(process, base + "/welcome")
                with sync_playwright() as playwright:
                    browser = playwright.chromium.launch(
                        headless=True, executable_path=chromium_executable(),
                        args=["--no-sandbox", "--disable-dev-shm-usage"],
                    )
                    page = browser.new_page()
                    page.add_init_script(BOOTSTRAP_STUB)
                    page.route("https://cdn.jsdelivr.net/**", lambda route: route.fulfill(
                        status=200, content_type="application/javascript", body="",
                    ))

                    markup = '<strong class="toast-markup">important</strong>'
                    open_toast(page, base, markup)
                    markup_result = page.evaluate("""() => ({
                        injectedMarkup: document.querySelectorAll('#toastContainer .toast-markup').length,
                        text: document.querySelector('#toastContainer .toast-body').textContent,
                        html: document.querySelector('#toastContainer .toast-body').innerHTML,
                        url: location.href
                    })""")
                    assert markup_result["injectedMarkup"] == 0, markup_result
                    assert markup_result["text"] == markup, markup_result
                    assert "&lt;strong" in markup_result["html"], markup_result
                    assert "toast=" not in markup_result["url"], markup_result
                    results.append({"case": "markup_remains_text", "result": markup_result})

                    open_toast(page, base, "Profile saved ✓", "success")
                    normal = page.evaluate("""() => ({
                        text: document.querySelector('#toastContainer .toast-body').textContent,
                        role: document.querySelector('#toastContainer .toast').getAttribute('role'),
                        live: document.querySelector('#toastContainer .toast').getAttribute('aria-live'),
                        atomic: document.querySelector('#toastContainer .toast').getAttribute('aria-atomic'),
                        classes: document.querySelector('#toastContainer .toast').className,
                        closeLabel: document.querySelector('#toastContainer .btn-close').getAttribute('aria-label'),
                        url: location.href
                    })""")
                    assert normal["text"] == "Profile saved ✓", normal
                    assert normal["role"] == "alert", normal
                    assert normal["live"] == "assertive", normal
                    assert normal["atomic"] == "true", normal
                    assert "bg-success" in normal["classes"], normal
                    assert normal["closeLabel"], normal
                    assert "toast=" not in normal["url"], normal
                    results.append({"case": "normal_toast_and_accessibility", "result": normal})

                    open_toast(page, base, "100% done")
                    percent = page.locator("#toastContainer .toast-body").text_content()
                    assert percent == "100% done", percent
                    results.append({"case": "percent_is_preserved", "result": percent})

                    set_language(page, base, "fr")
                    open_toast(page, base, "Profil enregistré", "success")
                    french = page.evaluate("""() => ({
                        text: document.querySelector('#toastContainer .toast-body').textContent,
                        closeLabel: document.querySelector('#toastContainer .btn-close').getAttribute('aria-label'),
                        language: document.documentElement.lang
                    })""")
                    assert french["text"] == "Profil enregistré", french
                    assert french["closeLabel"] == "Fermer", french
                    assert french["language"] == "fr", french
                    results.append({"case": "french_toast_and_close_label", "result": french})
                    browser.close()
            except Exception:
                print(log_path.read_text(errors="replace"), file=sys.stderr)
                raise
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
    print(json.dumps({"status": "PASS", "checks": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
