#!/usr/bin/env python3
"""Feeds page in a browser: folding, search, filters, details of a feed, return to the same place after an action.

Usage: python tests/browser/test_feeds_page.py
MOSAIC_TEST_SCREENSHOTS=<folder> keeps a picture of the page.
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


def write_feeds(data: Path) -> None:
    categories = [{"name": f"Topic {i:02}", "emoji": "📁", "feeds": [{"name": f"Feed {i:02}-{j}", "url": f"https://site{i}-{j}.example/feed"} for j in range(8)]}
                  for i in range(20)]
    categories.append({"name": "Énergie & <b>climat", "emoji": "⚡", "feeds": [
        {"name": "Local feed", "url": "https://local.example/feed", "language": "fr"},
        {"name": "Solaire", "url": "https://site1-1.example/feed"}]})
    (data / "feeds.json").write_text(json.dumps({"categories": categories}), encoding="utf-8")


def scenario(page, base: str, data: Path, shots: str | None) -> None:
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    shown = page.locator(".feed-cat:not(.d-none)")
    rows = page.locator(".feed-row:visible")
    category = page.locator(".feed-cat[data-name^='Énergie']")

    page.goto(base + "/feeds")
    assert shown.count() == 21 and rows.count() == 0   # everything folded
    assert shown.first.get_attribute("data-name").startswith("Énergie")
    category.locator(".cat-toggle").click()
    assert rows.count() == 2
    page.reload()
    assert rows.count() == 2, "an open category is not remembered"

    page.locator("#feedSearch").fill("solaire")   # a feed: shown at once
    assert shown.count() == 1 and rows.count() == 1
    page.locator("#feedSearch").fill("energie")   # a category, without the accent: with all its feeds, still folded
    assert shown.count() == 1 and rows.count() == 0
    page.locator("#feedSearch").fill("nothing like this")
    assert shown.count() == 0 and page.locator("#noMatch").is_visible()
    page.locator("#feedSearch").fill("")
    assert shown.count() == 21 and rows.count() == 2   # as before the search

    page.locator("#feedFilters [data-filter=error]").click()
    assert rows.count() == 1 and "Local feed" in rows.first.inner_text()
    page.locator("#feedFilters [data-filter=double]").click()
    assert rows.count() == 2 and shown.count() == 2
    page.locator("#feedFilters [data-filter=unread]").click()
    assert shown.count() == 21 and rows.count() == 0
    page.locator("#feedFilters [data-filter='']").click()
    if shots:
        page.screenshot(path=str(Path(shots) / "feeds-page.png"))

    page.locator("#toggleAll").click()
    assert rows.count() == 162 and page.locator("#toggleAll").inner_text() == "Tout replier"
    page.locator("#toggleAll").click()
    assert rows.count() == 0

    # Language of a feed at the bottom of the page: the page comes back to the same place, the category still open
    last = page.locator(".feed-cat").last
    last.locator(".cat-toggle").click()
    last.locator(".feed-details").last.click()
    modal = page.locator("#feedModal")
    modal.wait_for(state="visible")
    assert modal.locator("#feedModalUrl").get_attribute("href") == "https://site19-7.example/feed"
    before = page.evaluate("window.scrollY")
    assert before > 0
    modal.locator("select").select_option("de")
    modal.get_by_role("button", name="Sauvegarder").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert rows.count() == 8 and abs(page.evaluate("window.scrollY") - before) < 50, (before, page.evaluate("window.scrollY"))
    assert "de" in rows.last.inner_text()

    # Deletion of a feed found by a search: the confirmation is above, the search is kept
    page.locator("#feedSearch").fill("solaire")
    rows.first.locator(".feed-details").click()
    page.locator("#feedDeleteBtn").click()
    confirm = page.locator("#confirmModal")
    confirm.wait_for(state="visible")
    assert "Solaire" in confirm.inner_text() and not modal.is_visible()
    page.wait_for_timeout(400)   # end of the opening
    page.locator("#confirmOk").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert page.locator("#feedSearch").input_value() == "solaire" and page.locator("#noMatch").is_visible()
    saved = json.loads((data / "feeds.json").read_text(encoding="utf-8"))["categories"]
    assert [f["name"] for f in saved[-1]["feeds"]] == ["Local feed"], saved[-1]
    page.goto(base + "/feeds")   # by the menu: a new visit
    assert page.locator("#feedSearch").input_value() == ""

    # Menu of a category
    category.get_by_role("button", name="Actions sur").click()
    category.get_by_role("button", name="Renommer").click()
    page.locator("#renameCatModal").wait_for(state="visible")
    assert page.locator("#renameCatInput").input_value() == "Énergie & <b>climat"
    page.locator("#renameCatModal .btn-close").click()
    page.locator("#renameCatModal").wait_for(state="hidden")
    category.get_by_role("button", name="Actions sur").click()
    category.get_by_role("button", name="+ Flux").click()
    page.locator("#addFeedModal").wait_for(state="visible")
    page.locator("#feedUrl").fill("https://new.example/feed")
    page.locator("#feedName").fill("Nouveau")
    page.locator("#addFeedForm button[type=submit]").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert "Nouveau" in " ".join(rows.all_inner_texts()), "the category that received a feed is not open"

    # A feed in error that answers the Test button: the warning goes at once
    page.goto(base + "/feeds")
    page.route("**/feeds/test", lambda route: route.fulfill(status=200, content_type="application/json", body='{"ok": true, "titles": ["Un titre"]}'))
    page.locator("#errorFilter").click()
    assert rows.count() == 1
    rows.first.locator(".feed-details").click()
    modal.wait_for(state="visible")
    assert modal.locator("#feedModalFailure").is_visible()
    page.locator("#feedTestBtn").click()
    modal.get_by_text("l'alerte est retirée").wait_for(state="visible")
    assert not modal.locator("#feedModalFailure").is_visible()
    assert page.locator(".feed-health").count() == 0 and page.locator("#errorFilter").is_disabled() and "(0)" in page.locator("#errorFilter").inner_text()

    # Several feeds ticked: by the box of the category (only what is shown), then one by one
    page.goto(base + "/feeds")
    bar = page.locator("#selectionBar")
    assert not bar.is_visible()
    page.locator("#feedSearch").fill("feed 03-1")
    shown.first.locator(".cat-check").check()
    page.locator("#feedSearch").fill("")
    assert page.locator("#selectionCount").inner_text() == "1 flux coché", "a hidden feed was ticked"
    third = page.locator(".feed-cat[data-name='Topic 03']")
    third.locator(".cat-toggle").click()
    third.locator(".feed-label").nth(4).click()   # the line ticks too
    assert page.locator("#selectionCount").inner_text() == "2 flux cochés"
    assert third.locator(".cat-check").evaluate("e => e.indeterminate")
    if shots:
        page.screenshot(path=str(Path(shots) / "feeds-ticked.png"))
    page.locator("#selectionMove").click()
    move = page.locator("#moveModal")
    move.wait_for(state="visible")
    page.wait_for_timeout(400)
    assert "Feed 03-1, Feed 03-4" in move.inner_text() and not page.locator("#moveNew").is_visible()
    assert page.locator("#moveCategory option[value='Topic 03']").is_disabled()
    move.locator("button[type=submit]").click()   # nothing chosen: not sent
    assert move.is_visible()
    page.locator("#moveCategory").select_option(" ")
    page.locator("#moveNew").fill("Mes <i>choix</i>/1")
    if shots:
        page.screenshot(path=str(Path(shots) / "feeds-move.png"))
    move.locator("button[type=submit]").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert "2 flux déplacés vers « Mes <i>choix</i>/1 »" in page.locator("#toastContainer").inner_text()
    new = page.locator(".feed-cat[data-name^='Mes']")
    assert new.locator(".feed-row:visible").count() == 2 and not bar.is_visible()

    # One feed, from its details, to a category that exists
    new.locator(".feed-details").first.click()
    modal.wait_for(state="visible")
    page.wait_for_timeout(400)
    page.locator("#feedMoveBtn").click()
    move.wait_for(state="visible")
    page.locator("#moveCategory").select_option("Topic 00")
    move.locator("button[type=submit]").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert page.locator(".feed-cat[data-name='Topic 00'] .feed-row:visible").count() == 9

    # Deletion of the ticked feeds, after a question that names them
    new.locator(".cat-check").check()
    page.locator("#selectionDelete").click()
    confirm.wait_for(state="visible")
    assert "Feed 03-4" in confirm.inner_text()
    page.wait_for_timeout(400)
    page.locator("#confirmOk").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert "1 flux supprimé" in page.locator("#toastContainer").inner_text() and new.locator(".feed-row").count() == 0
    # A category with a "/" in its name, and nothing left in it
    new.get_by_role("button", name="Actions sur").click()
    new.get_by_role("button", name="Supprimer").click()
    confirm.wait_for(state="visible")
    page.wait_for_timeout(400)
    page.locator("#confirmOk").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert new.count() == 0

    # Merge: nothing can be sent before the summary, which follows the category to keep
    category.get_by_role("button", name="Actions sur").click()
    category.get_by_role("button", name="Fusionner avec").click()
    merge = page.locator("#mergeModal")
    merge.wait_for(state="visible")
    page.wait_for_timeout(400)
    assert page.locator("#mergeSubmit").is_disabled() and not page.locator("#mergeDetails").is_visible()
    page.locator("#mergeWith").select_option("Topic 01")
    merge.get_by_text("« Énergie & <b>climat » aura").wait_for(state="visible")
    page.locator("#mergeKeep2").check()
    merge.get_by_text("« Topic 01 » aura 10 flux").wait_for(state="visible")
    if shots:
        page.screenshot(path=str(Path(shots) / "feeds-merge.png"))
    page.locator("#mergeSubmit").click()
    page.locator("#toastContainer .toast.show").wait_for(state="visible")
    assert "« Énergie & <b>climat » fusionnée dans « Topic 01 »" in page.locator("#toastContainer").inner_text()
    assert category.count() == 0 and page.locator(".feed-cat[data-name='Topic 01'] .feed-row:visible").count() == 10

    for width in (375, 1280):
        page.set_viewport_size({"width": width, "height": 800})
        assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth"), f"the page is wider than {width} px"
        if width == 375 and shots:
            page.screenshot(path=str(Path(shots) / "feeds-page-phone.png"))
    assert not errors, errors


def main() -> int:
    result = {"case": "feeds page", "status": "PASS"}
    with tempfile.TemporaryDirectory(prefix="mosaic-feeds-") as folder:
        root = Path(folder)
        data = prepare_data(root)
        write_feeds(data)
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
                        page.route("**/feeds/detect", lambda route: route.fulfill(status=200, content_type="application/json", body='{"ok": false, "error": "offline"}'))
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
