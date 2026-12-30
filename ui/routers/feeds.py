"""Feeds page: categories, feeds, feed checks and detection, catalogue, YouTube imports."""
import asyncio
import calendar
import copy
import csv
import datetime
import io
import json
import re
import zipfile
from pathlib import Path
from xml.etree import ElementTree as ET
import feedparser
import httpx
from html.parser import HTMLParser
from urllib.parse import urljoin, urlparse, quote
from fastapi import APIRouter, Depends, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import HTMLResponse, RedirectResponse
import config
import feed_catalog
import feed_moves
import git_utils
import net
import storage
from i18n import lang_of, t
from web import templates, verify
from core import (
    LOG_FILE, _is_user_dir, feed_language_value, language_code, list_users, load_feeds, save_feeds,
    source_language_options,
)

router = APIRouter()


def _update_profiles(change) -> list[str]:
    """Runs change(profile) on every reader profile and saves those for which it returns True. Returns their files."""
    changed = []
    for user_dir in sorted(config.USERS_DIR.iterdir()) if config.USERS_DIR.is_dir() else []:
        if not _is_user_dir(user_dir):
            continue
        profile_file = user_dir / "profile.json"
        try:
            p = storage.read_json(profile_file)
        except (OSError, storage.DamagedFileError):
            continue   # a damaged profile is logged and left as it is
        if change(p):
            storage.write_json_atomic(profile_file, p)
            changed.append(f"users/{user_dir.name}/profile.json")
    return changed


def remove_category_from_profiles(cat_name: str) -> list[str]:
    """Removes a deleted category from every profile: categories, display order, feed choices.
    Returns the profile files changed."""
    def change(p):
        modified = False
        for key in ("categories", "category_order"):
            if isinstance(p.get(key), list) and cat_name in p[key]:
                p[key] = [c for c in p[key] if c != cat_name]
                modified = True
        if isinstance(p.get("feed_overrides"), dict) and cat_name in p["feed_overrides"]:
            del p["feed_overrides"][cat_name]
            modified = True
        return modified
    return _update_profiles(change)


def _parse_feed_errors(days: int = 7) -> dict:
    """Reads the logs of the last N days to find the feeds in error: those whose last reading failed.
    A feed read again since is not in error any more.

    Returns { feed_name: {"status": str, "last_seen": str, "reason": str, "occurrences": int} }.
    Matched line: `[WARN] Fetch error [RSS|YouTube] <feed_name>: <reason>`
    """
    health: dict[str, dict] = {}
    last_read: dict[str, datetime.datetime] = {}   # feed → last time a newsletter, or the Test button, read it
    cutoff = datetime.datetime.now() - datetime.timedelta(days=days)

    log_files: list[Path] = []
    if LOG_FILE.exists():
        log_files.append(LOG_FILE)
    # Logs rotated by the worker (issue #25): newsletter.log.1, .2… written to within the period
    for f in LOG_FILE.parent.glob(LOG_FILE.name + ".*"):
        if not f.name[len(LOG_FILE.name) + 1:].isdigit():
            continue
        try:
            if datetime.datetime.fromtimestamp(f.stat().st_mtime) > cutoff:
                log_files.append(f)
        except OSError:
            continue
    archive_dir = config.GIT_DIR / "log-archives"
    if archive_dir.exists():
        for f in sorted(archive_dir.glob("newsletter-*.log")):
            try:
                if datetime.datetime.fromtimestamp(f.stat().st_mtime) > cutoff:
                    log_files.append(f)
            except OSError:
                continue

    pattern = re.compile(
        r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) "
        r"\[WARN\] Fetch error \[(?P<name>[^\]]+)\](?: (?P<yt_name>[^:]+?))? ?: (?P<reason>.+)$"
    )

    read_pattern = re.compile(r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) \[INFO\] \[(?:RSS|YouTube)\] (?P<name>.+): (?:\d+ (?:article|video)\(s\)|answers the Test button)$")

    for log_file in log_files:
        try:
            for line in log_file.read_text(encoding="utf-8", errors="replace").splitlines():
                m = pattern.match(line)
                if not m:
                    if read := read_pattern.match(line):
                        ts = datetime.datetime.fromisoformat(read["ts"])
                        last_read[read["name"]] = max(ts, last_read.get(read["name"], ts))
                    continue
                try:
                    ts = datetime.datetime.strptime(m.group("ts"), "%Y-%m-%d %H:%M:%S")
                except ValueError:
                    continue
                if ts < cutoff:
                    continue
                # `[RSS] name` / `[YouTube] name` → the feed name follows the type
                name_in_log = m.group("name").strip()
                yt_name = (m.group("yt_name") or "").strip()
                feed_name = yt_name if name_in_log in ("RSS", "YouTube") and yt_name else name_in_log
                reason = m.group("reason").strip()
                # Short classification
                if "404" in reason:
                    status = "HTTP 404"
                elif "403" in reason:
                    status = "HTTP 403"
                elif "500" in reason or "502" in reason or "503" in reason:
                    status = "HTTP 5xx"
                elif "timed out" in reason.lower() or "timeout" in reason.lower():
                    status = "Timeout"
                elif "xml" in reason.lower() or "parse" in reason.lower():
                    status = "Parse error"
                else:
                    status = "Error"
                entry = health.get(feed_name)
                if entry is None or ts > entry["_last_dt"]:
                    health[feed_name] = {
                        "status": status,
                        "last_seen": ts.strftime("%Y-%m-%d %H:%M"),
                        "reason": reason[:120],
                        "occurrences": (entry["occurrences"] if entry else 0) + 1,
                        "_last_dt": ts,
                    }
                else:
                    entry["occurrences"] += 1
        except OSError:
            continue

    return {name: {k: v for k, v in entry.items() if k != "_last_dt"} for name, entry in health.items()
            if entry["_last_dt"] >= last_read.get(name, cutoff)}


def _feeds_view(categories: list[dict], readers: dict, health: dict) -> list[dict]:
    """What the Feeds page shows: categories and feeds in alphabetical order, with their counts. feeds.json keeps its order."""
    places: dict[str, list[str]] = {}   # normalized address → the categories that hold it
    for c in categories:
        for f in c.get("feeds", []):
            places.setdefault(feed_catalog.normalized_url(f.get("url", "")), []).append(c["name"])
    view = []
    for c in categories:
        feeds = []
        for f in c.get("feeds", []):
            others = list(places[feed_catalog.normalized_url(f.get("url", ""))])
            others.remove(c["name"])
            youtube = "youtube.com" in f.get("url", "")
            feeds.append({**f, "youtube": youtube, "host": "YouTube" if youtube else feed_catalog.host_of(f.get("url", "")),
                          "also_in": sorted(set(others), key=feed_catalog.sort_key), "health": health.get(f.get("name"))})
        videos = sum(f["youtube"] for f in feeds)
        view.append({**c, "feeds": sorted(feeds, key=lambda f: feed_catalog.sort_key(f.get("name", ""))), "videos": videos, "sites": len(feeds) - videos,
                     "errors": sum(bool(f["health"]) for f in feeds), "readers": readers.get(c["name"], 0)})
    return sorted(view, key=lambda c: feed_catalog.sort_key(c["name"]))


@router.get("/feeds", response_class=HTMLResponse)
def feeds_page(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    categories = feeds_data.get("categories", [])
    reader_cats = [u.get("categories") or [] for u in list_users()]   # how many readers use each category
    readers = {c["name"]: sum(c["name"] in cats for cats in reader_cats) for c in categories}
    return templates.TemplateResponse(request, "feeds.html", {
        "request": request,
        "categories": _feeds_view(categories, readers, _parse_feed_errors(days=7)),
        "label_languages": config.LANGUAGES,
        "source_language_options": source_language_options(feeds_data, extra=config.OTHER_SOURCE_LANGUAGES),
        "version": config.APP_VERSION,
    })


@router.post("/feeds/category")
def add_category(
    request: Request,
    name: str = Form(...),
    emoji: str = Form("📁"),
    _=Depends(verify),
):
    data = load_feeds()
    if any(c["name"] == name for c in data["categories"]):
        raise HTTPException(status_code=400, detail="Category already exists")
    data["categories"].append({"name": name, "emoji": emoji, "feeds": []})
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): add category "{name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category “{name}” created.', name=name))}", status_code=303)


@router.post("/feeds/category/{cat_name:path}/rename")
async def rename_category(request: Request, cat_name: str, _=Depends(verify)):
    """Renames a category in feeds.json AND in every user profile; also saves the names shown in the
    newsletters of other languages ("labels": {"fr": "..."}, label_<code> fields; empty = the name itself)."""
    form = await request.form()
    new_name = str(form.get("new_name", "")).strip()
    if not new_name:
        raise HTTPException(status_code=400, detail="Empty name")
    data = load_feeds()
    cat = next((c for c in data["categories"] if c["name"] == cat_name), None)
    if cat is None:
        raise HTTPException(status_code=404, detail="Category not found")
    if new_name != cat_name and any(c["name"] == new_name for c in data["categories"]):
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'A category with this name already exists.'))}&toast_type=danger", status_code=303)
    labels = {code: str(form.get(f"label_{code}", "")).strip()[:80] for code in config.LANGUAGES}
    labels = {k: v for k, v in labels.items() if v}
    if labels:
        cat["labels"] = labels
    else:
        cat.pop("labels", None)
    cat["name"] = new_name
    save_feeds(data)
    if new_name == cat_name:
        git_utils.commit(f'feat(feeds): translations of the category "{cat_name}"', ["feeds.json"])
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category saved.'))}", status_code=303)

    def change(p):
        modified = False
        for key in ("categories", "category_order"):
            if p.get(key) and cat_name in p[key]:
                p[key] = [new_name if c == cat_name else c for c in p[key]]
                modified = True
        if p.get("feed_overrides") and cat_name in p["feed_overrides"]:
            p["feed_overrides"][new_name] = p["feed_overrides"].pop(cat_name)
            modified = True
        return modified

    files_changed = ["feeds.json", *_update_profiles(change)]
    git_utils.commit(
        f'feat(feeds): rename category "{cat_name}" → "{new_name}"',
        files_changed
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category renamed to “{name}”.', name=new_name))}", status_code=303)


@router.post("/feeds/category/{cat_name:path}/feed")
def add_feed(
    request: Request,
    cat_name: str,
    feed_name: str = Form(...),
    feed_url: str = Form(...),
    feed_language: str = Form(""),
    _=Depends(verify),
):
    data = load_feeds()
    for cat in data["categories"]:
        if cat["name"] == cat_name:
            if any(f["url"] == feed_url for f in cat.get("feeds", [])):
                raise HTTPException(status_code=400, detail="Feed URL already exists")
            feed = {"name": feed_name, "url": feed_url}
            if feed_language_value(feed_language):
                feed["language"] = feed_language_value(feed_language)
            cat.setdefault("feeds", []).append(feed)
            break
    else:
        raise HTTPException(status_code=404, detail="Category not found")
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): add feed "{feed_name}" to category "{cat_name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Feed “{name}” added.', name=feed_name))}", status_code=303)


@router.post("/feeds/category/{cat_name:path}/feed/language")
def set_feed_language(request: Request, cat_name: str, feed_url: str = Form(...), language: str = Form(""), _=Depends(verify)):
    """Language of a feed (issue #11): a code, "auto" (detected per item by the AI) or empty (the feed's own)."""
    value = feed_language_value(language)
    if language.strip() and not value:
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'Unknown language code: {code}', code=language.strip()[:20]))}&toast_type=danger", status_code=303)
    data = load_feeds()
    cat = next((c for c in data["categories"] if c["name"] == cat_name), None)
    feed = next((f for f in (cat or {}).get("feeds", []) if f.get("url") == feed_url), None)
    if feed is None:
        raise HTTPException(status_code=404, detail="Feed not found")
    if value:
        feed["language"] = value
    else:
        feed.pop("language", None)
    save_feeds(data)
    name = feed.get("name", feed_url)
    git_utils.commit(f'feat(feeds): language of "{name}" = {value or "from the feed"}', ["feeds.json"])
    msg = t(request, "Language of “{name}” saved.", name=name)
    return RedirectResponse(f"/feeds?toast={quote(msg)}", status_code=303)


@router.post("/feeds/category/{cat_name:path}/feed/delete")
def delete_feed(request: Request, cat_name: str, feed_url: str = Form(...), feed_name: str = Form(""), _=Depends(verify)):
    data = load_feeds()
    feeds = next((c.get("feeds", []) for c in data["categories"] if c["name"] == cat_name), [])
    same = [f for f in feeds if f.get("url") == feed_url]
    # The same address may be there twice, under two names
    feed = next((f for f in same if f.get("name") == feed_name), same[0] if same else {"name": feed_url})
    feeds[:] = [f for f in feeds if f is not feed]
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): remove feed from category "{cat_name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Feed “{name}” deleted.', name=feed.get('name', feed_url)))}&toast_type=warning", status_code=303)


# After "…/feed/delete", which this address would match too: a category may have a "/" in its name
@router.post("/feeds/category/{cat_name:path}/delete")
def delete_category(request: Request, cat_name: str, _=Depends(verify)):
    data = load_feeds()
    data["categories"] = [c for c in data["categories"] if c["name"] != cat_name]
    save_feeds(data)
    # The readers lose it too, as a rename updates them (issue #1)
    profiles = remove_category_from_profiles(cat_name)
    git_utils.commit(
        f'feat(feeds): remove category "{cat_name}"',
        ["feeds.json", *profiles]
    )
    msg = t(request, 'Category “{name}” deleted.', name=cat_name)
    if profiles:
        msg += " " + t(request, "It was removed from {n} reader profile(s).", n=len(profiles))
    return RedirectResponse(f"/feeds?toast={quote(msg)}&toast_type=warning", status_code=303)


# ── Several feeds at once ─────────────────────────────────────────────────────

def _selection(request: Request, feeds: str) -> list[dict]:
    """The ticked feeds: a JSON list of {"category", "name", "url"}."""
    try:
        items = json.loads(feeds)
    except ValueError:
        items = None
    if not isinstance(items, list) or not all(isinstance(i, dict) and all(isinstance(i.get(k), str) for k in ("category", "name", "url")) for i in items):
        raise HTTPException(status_code=400, detail=t(request, "This selection cannot be read: reload the page."))
    return items


def _to_feeds(message: str, kind: str = "success") -> RedirectResponse:
    return RedirectResponse(f"/feeds?toast={quote(message)}&toast_type={kind}", status_code=303)


@router.post("/feeds/selection/move")
def move_feeds(request: Request, feeds: str = Form(""), category: str = Form(""), new_category: str = Form(""), _=Depends(verify)):
    """Moves the ticked feeds to a category, created when it is new; the readers keep what they received (feed_moves)."""
    chosen = _selection(request, feeds)
    data = load_feeds()
    before = copy.deepcopy(data)
    names = {c["name"] for c in data["categories"]}
    target = category if category.strip() else " ".join(new_category.split())[:100]
    if not target or (category.strip() and category not in names):
        raise HTTPException(status_code=400, detail=t(request, "Choose a category."))
    if target not in names:
        data["categories"].append({"name": target, "emoji": "📁", "feeds": []})
    moves, already = feed_moves.move(data, chosen, target)
    if not moves:
        return _to_feeds(t(request, "None of these feeds had to move: reload the page if it is not up to date."), "warning")
    save_feeds(data)
    profiles = _update_profiles(lambda p: feed_moves.update_profile(p, moves, target, before, data))
    git_utils.commit(f'feat(feeds): move {len(moves)} feed(s) to category "{target}"', ["feeds.json", *profiles])
    n = len(moves) - already
    parts = []
    if n:
        parts.append(t(request, "1 feed moved to “{name}”.", name=target) if n == 1 else t(request, "{n} feeds moved to “{name}”.", n=n, name=target))
    if already:
        parts.append(t(request, "{n} was already in “{name}”: only the other one is removed.", n=1, name=target) if already == 1 else
                     t(request, "{n} were already in “{name}”: only the others are removed.", n=already, name=target))
    if profiles:
        parts.append(t(request, "1 profile updated.") if len(profiles) == 1 else t(request, "{n} profiles updated.", n=len(profiles)))
    return _to_feeds(" ".join(parts))


@router.post("/feeds/selection/delete")
def delete_feeds(request: Request, feeds: str = Form(""), _=Depends(verify)):
    chosen = _selection(request, feeds)
    data = load_feeds()
    n = len(feed_moves.take(data, chosen))
    if not n:
        return _to_feeds(t(request, "These feeds are not there any more: reload the page."), "warning")
    save_feeds(data)
    git_utils.commit(f"feat(feeds): remove {n} feed(s)", ["feeds.json"])
    return _to_feeds(t(request, "1 feed deleted.") if n == 1 else t(request, "{n} feeds deleted.", n=n), "warning")


# ── Two categories into one ───────────────────────────────────────────────────

def _merged(request: Request, source: str, target: str) -> tuple[dict, dict, list[dict], int]:
    """feeds.json before and after the merge of two categories (nothing is saved), the moves and the duplicates."""
    before = load_feeds()
    names = {c["name"] for c in before["categories"]}
    if source == target or source not in names or target not in names:
        raise HTTPException(status_code=400, detail=t(request, "Choose two categories that exist."))
    after = copy.deepcopy(before)
    moves, duplicates = feed_moves.merge(after, source, target)
    return before, after, moves, duplicates


@router.get("/feeds/merge/summary")
def merge_summary(request: Request, source: str, target: str, _=Depends(verify)):
    """What the merge will do, one sentence per line, shown before it is confirmed."""
    _before, after, _moves, duplicates = _merged(request, source, target)
    n = len(feed_moves.urls(after, target))
    removed = "" if not duplicates else " (" + (t(request, "1 duplicate removed") if duplicates == 1 else t(request, "{n} duplicates removed", n=duplicates)) + ")"
    lines = [(t(request, "“{name}” will have 1 feed", name=target) if n == 1 else t(request, "“{name}” will have {n} feeds", name=target, n=n)) + removed + "."]
    readers: dict[str, list[str]] = {}
    for u in list_users():
        readers.setdefault(feed_moves.merge_effect(u, source, target), []).append(str(u.get("name") or u["_dirname"]))
    for effect, text in (
        ("target", t(request, "Will also receive the feeds of “{name}”: ", name=source)),
        ("source", t(request, "Will also receive the feeds of “{name}”: ", name=target)),
        ("choice", t(request, "Chose their feeds one by one and keep exactly their choice: ")),
        ("both", t(request, "Already follow both and keep the same feeds: ")),
    ):
        if effect in readers:
            lines.append(text + ", ".join(readers[effect]) + ".")
    if set(readers) - {""}:
        # A reader of both had this number of articles twice
        lines.append(t(request, "The two sections become one: each subscriber's maximum number of articles per category applies once to it."))
    else:
        lines.append(t(request, "No subscriber follows these categories."))
    return {"lines": lines}


@router.post("/feeds/merge")
def merge_categories(request: Request, source: str = Form(...), target: str = Form(...), _=Depends(verify)):
    """The feeds of "source" join "target", which keeps its name, emoji and translations; the profiles follow."""
    before, after, moves, _duplicates = _merged(request, source, target)
    save_feeds(after)
    profiles = _update_profiles(lambda p: feed_moves.merge_profile(p, moves, source, target, before, after))
    git_utils.commit(f'feat(feeds): merge category "{source}" into "{target}"', ["feeds.json", *profiles])
    message = t(request, "“{source}” merged into “{name}”.", source=source, name=target)
    if profiles:
        message += " " + (t(request, "1 profile updated.") if len(profiles) == 1 else t(request, "{n} profiles updated.", n=len(profiles)))
    return _to_feeds(message)


_YT_CHANNEL_RE = re.compile(r"channel_id=(UC[\w-]+)")


_YT_URL_RE     = re.compile(r"youtube\.com/(?:channel|c|user)/(UC[\w-]+|[\w-]+)")


_YT_HANDLE_RE  = re.compile(r"youtube\.com/@([\w.-]+)")


def _extract_yt_channel_id(url: str) -> str | None:
    """Extracts the UC... channel_id from any YouTube URL."""
    m = _YT_CHANNEL_RE.search(url)
    if m:
        return m.group(1)
    m = _YT_URL_RE.search(url)
    if m and m.group(1).startswith("UC"):
        return m.group(1)
    return None


async def _yt_channel_info(url: str, request: Request = None) -> dict:
    """
    From a YouTube URL (channel, @handle, RSS),
    returns {"ok": True, "rss_url": ..., "name": ...} or {"ok": False, "error": ...}.
    """
    ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
    headers = {
        "User-Agent": ua,
        "Accept-Language": "en-US,en;q=0.9",
        # Skip the YouTube GDPR consent page (redirect to consent.youtube.com)
        "Cookie": "CONSENT=YES+cb; SOCS=CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiAjr2oBg",
    }

    channel_id = _extract_yt_channel_id(url)
    fetch_url  = url

    # Already an RSS URL: rebuild the channel URL to get the name
    if "feeds/videos.xml" in url and channel_id:
        fetch_url = f"https://www.youtube.com/channel/{channel_id}"

    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=net.CLICK_TIMEOUT) as client:
            resp = await client.get(fetch_url, headers=headers)
            html = resp.text

        # Make sure we did not land on the consent page
        if "consent.youtube.com" in str(resp.url):
            return {"ok": False, "error": t(request, "YouTube asks for consent — the page cannot be reached")}

        # Name: og:title or <title>
        m = re.search(r'<meta[^>]+property=["\']og:title["\'][^>]+content=["\']([^"\']+)["\']', html)
        name = m.group(1).strip() if m else ""
        if not name:
            m = re.search(r"<title>([^<]+)</title>", html, re.IGNORECASE)
            name = m.group(1).replace(" - YouTube", "").strip() if m else ""

        # channel_id, if not found in the URL yet
        if not channel_id:
            for pattern in [
                r'"channelId"\s*:\s*"(UC[\w-]+)"',
                r'channel_id=(UC[\w-]+)',
                r'"externalId"\s*:\s*"(UC[\w-]+)"',
                r'/channel/(UC[\w-]+)',
            ]:
                m = re.search(pattern, html)
                if m:
                    channel_id = m.group(1)
                    break

        if not channel_id:
            return {"ok": False, "error": t(request, "Channel id not found. Try the /channel/UCxxxxxxx URL directly.")}

        rss_url = f"https://www.youtube.com/feeds/videos.xml?channel_id={channel_id}"
        return {"ok": True, "rss_url": rss_url, "name": name or channel_id}

    except Exception as e:
        return {"ok": False, "error": net.error_text(request, e, fetch_url)}


@router.post("/feeds/youtube-info")
async def youtube_info(request: Request, _=Depends(verify)):
    body = await request.json()
    url  = (body.get("url") or "").strip()
    if not url:
        return {"ok": False, "error": t(request, "Missing URL")}
    # Also accepts a bare UCxxxxxxxxx id
    if re.fullmatch(r"UC[\w-]+", url):
        url = f"https://www.youtube.com/channel/{url}"
    if not url.startswith("http"):
        return {"ok": False, "error": t(request, "Invalid URL")}
    return await _yt_channel_info(url, request)


def _log_answer(url: str) -> None:
    """A feed of feeds.json that answers the Test button is written in the shared log: it is not in error any more."""
    names = {" ".join(str(f.get("name", "")).split()) for c in load_feeds()["categories"] for f in c.get("feeds", []) if f.get("url") == url}
    try:
        with LOG_FILE.open("a", encoding="utf-8") as log:
            log.writelines(f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} [INFO] [RSS] {name}: answers the Test button\n" for name in sorted(names))
    except OSError:
        pass   # without a log, the warning stays until the next newsletter


@router.post("/feeds/test")
async def test_feed(request: Request, _=Depends(verify)):
    body = await request.json()
    url = body.get("url", "")
    # YouTube feeds cannot be tested over HTTP from this server (TLS fingerprinting).
    # Only the format is checked.
    if "youtube.com/feeds/videos.xml" in url:
        m = _YT_CHANNEL_RE.search(url)
        if m:
            return {"ok": True, "titles": [], "feed_title": f"YouTube channel {m.group(1)}"}
        return {"ok": False, "error": t(request, "Invalid YouTube URL (no channel_id)")}
    try:
        parsed = await _fetch_feed(url)
        if not parsed.entries:
            return {"ok": False, "error": _no_entry_text(request, parsed, t(request, "Invalid or unreachable feed"))}
        await asyncio.to_thread(_log_answer, url)
        titles = [e.get("title", "(sans titre)") for e in parsed.entries[:3]]
        return {"ok": True, "titles": titles, "feed_title": parsed.feed.get("title", url), "language": language_code(parsed.feed.get("language", ""))}
    except Exception as e:
        return {"ok": False, "error": net.error_text(request, e, url)}


class _LinkParser(HTMLParser):
    """Extracts the <link rel="alternate" type="application/rss+xml|atom+xml"> tags."""
    def __init__(self):
        super().__init__()
        self.feeds: list[dict] = []

    def handle_starttag(self, tag, attrs):
        if tag != "link":
            return
        d = dict(attrs)
        if d.get("rel") == "alternate" and d.get("type", "") in (
            "application/rss+xml", "application/atom+xml"
        ):
            href = d.get("href", "").strip()
            if href:
                self.feeds.append({"url": href, "name": d.get("title", "").strip()})


# Same text as $FeedUserAgent in lib/Mosaic.Feeds.ps1: a site must answer the Test button as it answers a newsletter
FEED_USER_AGENT = "mosaic-digest (+https://github.com/apetitjean/mosaic-digest)"


async def _fetch_feed(url: str):
    """Fetches and parses a feed. Raises when the site does not answer.
    feedparser never downloads by itself: it has no time limit and would stop the whole interface (issue #61)."""
    async with httpx.AsyncClient(follow_redirects=True, timeout=net.CLICK_TIMEOUT) as client:
        resp = await client.get(url, headers={"User-Agent": FEED_USER_AGENT})
    # In a thread: a large feed takes a while to parse, and the other pages must go on
    parsed = await asyncio.to_thread(feedparser.parse, resp.content, response_headers=dict(resp.headers))
    parsed["status"] = resp.status_code   # explains a feed without entry
    return parsed


def _no_entry_text(request: Request, parsed, otherwise: str) -> str:
    """Why a feed that was read has no article: the error of the site, else the given text."""
    status = parsed.get("status")
    return t(request, "The site answers with the error {code}.", code=status) if status and status >= 400 else otherwise



# ── Catalogue (issue #8) ──────────────────────────────────────────────────────

@router.get("/feeds/catalog", response_class=HTMLResponse)
def catalog_page(request: Request, source: str = "", topic: str = "", _=Depends(verify)):
    """The topics of both lists, or the feeds of one topic. The Kagi list is downloaded here, once a day at most."""
    lang = lang_of(request)
    label = lambda c: (c.get("labels") or {}).get(lang) or c["name"]
    context = {"request": request, "label": label, "kagi_page": feed_catalog.KAGI_PAGE, "version": config.APP_VERSION}
    if source or topic:
        found = feed_catalog.find_topic(source, topic, refresh=True)
        if not found:
            raise HTTPException(status_code=404, detail=t(request, "This topic is not in the catalogue any more."))
        feeds_data = load_feeds()
        present = feed_catalog.present_urls(feeds_data)
        rows = [{**f, "host": feed_catalog.host_of(f["url"]), "aggregator": feed_catalog.is_aggregator(f["url"]),
                 "present": present.get(feed_catalog.normalized_url(f["url"]))} for f in found["feeds"]]
        return templates.TemplateResponse(request, "feed_catalog_topic.html", {
            **context, "source": source, "topic": found, "rows": rows, "batch": feed_catalog.CHECK_BATCH,
            "topic_names": list(feed_catalog.names_of(found).values()),
            "categories": sorted((c["name"] for c in feeds_data.get("categories", [])), key=feed_catalog.sort_key),
        })
    kagi = feed_catalog.kagi()
    kagi["topics"] = sorted(kagi["topics"], key=lambda c: feed_catalog.sort_key(label(c)))
    kagi["places"] = [c for c in kagi["topics"] if feed_catalog.is_place(c)]
    names = {**config.OTHER_SOURCE_LANGUAGES, **config.LANGUAGES}
    languages = {c["language"]: names.get(language_code(c["language"]), c["language"]) for c in kagi["topics"] if c["language"]}
    return templates.TemplateResponse(request, "feed_catalog.html", {
        **context, "mosaic": feed_catalog.mosaic(), "kagi": kagi, "languages": dict(sorted(languages.items(), key=lambda x: feed_catalog.sort_key(x[1]))),
    })


def _catalog_topic(request: Request, source, topic, urls) -> dict:
    """The topic of a request, all its addresses checked: this server only reads and adds feeds of the catalogue."""
    found = feed_catalog.find_topic(source, topic)
    known = {f["url"] for f in found["feeds"]} if found else set()
    if not found or any(not isinstance(u, str) or u not in known for u in urls):
        raise HTTPException(status_code=400, detail=t(request, "This source is not in the catalogue any more: reload the page."))
    return found


async def _check_catalog_feed(request: Request, url: str) -> dict:
    if "youtube.com/feeds/videos.xml" in url:   # not readable from a server, see test_feed
        return {"url": url, "ok": True, "name": "", "language": "", "latest": "", "titles": []}
    try:
        parsed = await asyncio.wait_for(_fetch_feed(url), timeout=20)
    except asyncio.TimeoutError:
        return {"url": url, "ok": False, "error": t(request, "The site is too slow to answer.")}
    except Exception as e:
        return {"url": url, "ok": False, "error": net.error_text(request, e, url)}
    if not parsed.entries:
        return {"url": url, "ok": False, "error": _no_entry_text(request, parsed, t(request, "No article in this feed."))}
    dates = [calendar.timegm(d) for e in parsed.entries if (d := e.get("published_parsed") or e.get("updated_parsed"))]
    now = datetime.datetime.now(datetime.timezone.utc).timestamp()
    latest = max((d for d in dates if d <= now + 86400), default=None)   # a date far in the future is a mistake of the site
    clean = lambda text, limit: " ".join(str(text or "").split())[:limit]
    return {"url": url, "ok": True, "name": clean(parsed.feed.get("title"), 200), "language": language_code(parsed.feed.get("language", "")),
            "latest": f"{datetime.datetime.fromtimestamp(latest):%Y-%m-%d}" if latest else "",
            "titles": [clean(e.get("title"), 160) for e in parsed.entries[:3] if e.get("title")]}


@router.post("/feeds/catalog/check")
async def catalog_check(request: Request, _=Depends(verify)):
    """Reads a few feeds of a topic: name, language, date of the latest item, latest titles, or why it failed."""
    body = await request.json()
    urls = body.get("urls") if isinstance(body, dict) else None
    if not isinstance(urls, list) or not 1 <= len(urls) <= feed_catalog.CHECK_BATCH:
        raise HTTPException(status_code=400, detail="Invalid request")
    await asyncio.to_thread(_catalog_topic, request, body.get("source"), body.get("topic"), urls)
    return {"feeds": await asyncio.gather(*[_check_catalog_feed(request, u) for u in urls])}


@router.post("/feeds/catalog/import")
async def catalog_import(request: Request, _=Depends(verify)):
    form = await request.form()
    source, topic_name = form.get("source", ""), form.get("topic", "")
    numbers = sorted(int(k[4:]) for k in form if re.fullmatch(r"sel_\d{1,5}", k))
    chosen = [{"url": form.get(f"url_{i}", ""), "name": form.get(f"name_{i}", ""), "language": language_code(form.get(f"language_{i}", ""))}
              for i in numbers]
    topic = _catalog_topic(request, source, topic_name, [c["url"] for c in chosen])
    if not chosen:
        back = f"/feeds/catalog?source={quote(source)}&topic={quote(topic_name, safe='')}"
        return RedirectResponse(f"{back}&toast_type=warning&toast={quote(t(request, 'No source ticked.'))}", status_code=303)

    data = load_feeds()
    existing = {c["name"] for c in data["categories"]}
    category = form.get("category", "") or " ".join(form.get("new_category", "").split())[:100]
    if not category or (form.get("category") and category not in existing):
        raise HTTPException(status_code=400, detail=t(request, "Choose a category."))
    added, skipped = feed_catalog.add_to(data, source, topic, category, chosen)
    parts = []
    if added:
        save_feeds(data)
        git_utils.commit(f'feat(feeds): add {added} feed(s) of the catalogue to category "{category}"', ["feeds.json"])
        parts.append(t(request, "{n} source(s) added to “{name}”.", n=added, name=category))
        if category not in existing:
            parts.append(t(request, "New category: tick it in the profile of the subscribers who want it."))
    if skipped:
        parts.append(t(request, "{n} already present, skipped", n=skipped) + ".")
    return RedirectResponse(f"/feeds?toast={quote(' '.join(parts))}", status_code=303)


@router.post("/feeds/detect")
async def detect_feed(request: Request, _=Depends(verify)):
    body = await request.json()
    url = body.get("url", "").strip()
    if not url:
        return {"ok": False, "error": t(request, "Missing URL")}

    # Step 1: the URL may already be a valid RSS feed
    try:
        parsed = await _fetch_feed(url)
    except Exception as e:
        return {"ok": False, "error": net.error_text(request, e, url)}
    if parsed.entries:
        return {"ok": True, "feeds": [{"url": url, "name": parsed.feed.get("title", ""), "language": language_code(parsed.feed.get("language", ""))}]}

    # Step 2: fetch the HTML page and look for <link rel="alternate">
    headers = {"User-Agent": "Mozilla/5.0 (compatible; NewsletterDetector/1.0)"}
    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=net.CLICK_TIMEOUT) as client:
            resp = await client.get(url, headers=headers)
            html_content = resp.text
    except Exception as e:
        return {"ok": False, "error": net.error_text(request, e, url)}

    link_parser = _LinkParser()
    try:
        link_parser.feed(html_content)
    except Exception:
        pass

    feeds = []
    for f in link_parser.feeds:
        abs_url = urljoin(url, f["url"])
        try:
            p = await _fetch_feed(abs_url)
        except Exception:
            p = feedparser.parse(b"")   # listed with the name given by the page
        name = f["name"] or p.feed.get("title", "") if not p.bozo else f["name"]
        feeds.append({"url": abs_url, "name": name or abs_url, "language": language_code(p.feed.get("language", ""))})

    if feeds:
        return {"ok": True, "feeds": feeds}

    # Step 3: try the usual paths
    base_url = f"{urlparse(url).scheme}://{urlparse(url).netloc}"
    for path in ["/feed", "/rss", "/feed.xml", "/rss.xml", "/atom.xml",
                 "/feeds/posts/default", "/feed/rss2"]:
        candidate = base_url + path
        try:
            p = await _fetch_feed(candidate)
        except httpx.TransportError:
            break                       # the site no longer answers
        except Exception:
            continue
        if not p.bozo and p.entries:
            feeds.append({"url": candidate, "name": p.feed.get("title", candidate), "language": language_code(p.feed.get("language", ""))})
            break

    if feeds:
        return {"ok": True, "feeds": feeds}

    return {"ok": False, "error": t(request, "No RSS feed found on this site")}


def _parse_csv(content: str) -> list[dict]:
    """Parses the Google Takeout CSV (current format): id, URL, title."""
    channels = []
    try:
        reader = csv.DictReader(content.splitlines())
        for row in reader:
            # Column names are in French or English depending on the account locale
            channel_id = (
                row.get("ID des chaînes") or row.get("Channel Id") or ""
            ).strip()
            title = (
                row.get("Titres des chaînes") or row.get("Channel Title") or ""
            ).strip()
            if channel_id.startswith("UC"):
                rss_url = f"https://www.youtube.com/feeds/videos.xml?channel_id={channel_id}"
                channels.append({"name": title or channel_id, "url": rss_url})
    except Exception:
        pass
    return channels


def _parse_opml(xml_content: str) -> list[dict]:
    """Extracts the YouTube channels from OPML content (old Takeout format)."""
    try:
        root = ET.fromstring(xml_content)
    except ET.ParseError:
        return []
    channels = []
    for outline in root.iter("outline"):
        url = outline.get("xmlUrl", "")
        if "youtube.com/feeds" in url:
            name = (outline.get("title") or outline.get("text") or "Unnamed channel").strip()
            channels.append({"name": name, "url": url})
    return channels


async def _extract_channels(file: UploadFile) -> list[dict]:
    """Accepts a Google Takeout ZIP (CSV or OPML), or a CSV, XML or OPML file."""
    data = await file.read()
    fname = (file.filename or "").lower()

    if fname.endswith(".zip"):
        try:
            with zipfile.ZipFile(io.BytesIO(data)) as zf:
                names = zf.namelist()
                # Prefer files whose name contains "abonnement" or "subscription"
                priority = sorted(
                    names,
                    key=lambda n: 0 if any(
                        k in n.lower() for k in ("abonnement", "subscription")
                    ) else 1,
                )
                for name in priority:
                    nl = name.lower()
                    if nl.endswith(".csv"):
                        content = zf.read(name).decode("utf-8", errors="replace")
                        channels = _parse_csv(content)
                        if channels:
                            return channels
                    elif nl.endswith((".xml", ".opml")):
                        content = zf.read(name).decode("utf-8", errors="replace")
                        channels = _parse_opml(content)
                        if channels:
                            return channels
        except zipfile.BadZipFile:
            return []
        return []

    if fname.endswith(".csv"):
        return _parse_csv(data.decode("utf-8", errors="replace"))

    return _parse_opml(data.decode("utf-8", errors="replace"))


@router.get("/feeds/import-youtube", response_class=HTMLResponse)
def import_youtube_page(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    return templates.TemplateResponse(request, "import_youtube.html", {
        "request": request,
        "categories": [c["name"] for c in feeds_data.get("categories", [])],
        "version": config.APP_VERSION,
    })


@router.post("/feeds/import-youtube", response_class=HTMLResponse)
async def import_youtube_parse(
    request: Request,
    file: UploadFile = File(...),
    _=Depends(verify),
):
    channels = await _extract_channels(file)
    feeds_data = load_feeds()
    categories = [c["name"] for c in feeds_data.get("categories", [])]
    return templates.TemplateResponse(request, "import_youtube_assign.html", {
        "request": request,
        "channels": channels,
        "categories": categories,
        "channels_json": json.dumps(channels, ensure_ascii=False),
        "version": config.APP_VERSION,
    })


@router.post("/feeds/import-youtube/confirm")
async def import_youtube_confirm(request: Request, _=Depends(verify)):
    form = await request.form()
    channels = json.loads(form.get("channels_json", "[]"))

    data = load_feeds()
    added = skipped = 0

    for i, ch in enumerate(channels):
        if not form.get(f"sel_{i}"):
            continue
        cat_name = form.get(f"cat_{i}", "")
        if not cat_name:
            continue
        for cat in data["categories"]:
            if cat["name"] == cat_name:
                existing = [f["url"] for f in cat.get("feeds", [])]
                if ch["url"] not in existing:
                    cat.setdefault("feeds", []).append({"name": ch["name"], "url": ch["url"]})
                    added += 1
                else:
                    skipped += 1
                break

    save_feeds(data)
    if added > 0:
        git_utils.commit(
            f"feat(feeds): import {added} YouTube channels from subscriptions",
            ["feeds.json"],
        )
    return RedirectResponse(f"/feeds?yt_added={added}&yt_skipped={skipped}", status_code=303)
