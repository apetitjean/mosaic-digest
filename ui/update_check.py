"""New release check (issue #9).

Once a day, and at start-up, the latest release of Mosaic is read from the GitHub API and compared with
APP_VERSION. The result is cached in cache/update-check.json: pages read the cache and never wait for
GitHub; a stale cache starts a check in a background thread.

Privacy: the request only downloads public information. No version, identifier or usage data is sent
(User-Agent "mosaic-digest", no query string); GitHub sees the IP address, as for any download.
UPDATE_CHECK=false in .env (Settings > General) turns it off. Errors are logged, never shown.
"""
import datetime
import json
import os
import re
import threading
import time
from pathlib import Path

import httpx

import config
import settings_store

# UPDATE_CHECK_URL replaces the address (tests, forks)
DEFAULT_URL = "https://api.github.com/repos/apetitjean/mosaic-digest/releases/latest"
CHECK_EVERY_SECONDS = 24 * 3600
UPDATE_COMMAND = "git pull && docker compose up -d --build"
_VERSION_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)$")
_lock = threading.Lock()
_running = False


def parse_version(text: str):
    """(major, minor, patch) of "1.2.3" or "v1.2.3"; None for anything else (pre-release suffixes included)."""
    m = _VERSION_RE.match((text or "").strip())
    return tuple(int(x) for x in m.groups()) if m else None


def is_newer(candidate: str, current: str) -> bool:
    a, b = parse_version(candidate), parse_version(current)
    return bool(a and b and a > b)


def enabled() -> bool:
    return settings_store.get_bool("UPDATE_CHECK", True)


def _url() -> str:
    return os.environ.get("UPDATE_CHECK_URL", "").strip() or DEFAULT_URL


def _cache_file() -> Path:
    return config.DATA_DIR / "cache" / "update-check.json"


def read_cache() -> dict:
    try:
        data = json.loads(_cache_file().read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _write_cache(data: dict) -> None:
    f = _cache_file()
    try:
        f.parent.mkdir(parents=True, exist_ok=True)
        tmp = f.with_suffix(".tmp")
        tmp.write_text(json.dumps(data, indent=2), encoding="utf-8")
        tmp.replace(f)
    except OSError as e:
        _log(f"cache not written: {e}")


def _log(message: str) -> None:
    """One line in the shared log (MOSAIC_LOG_FILE), the format of the generator."""
    line = f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} [WARN] [UPDATE] {message}"
    print(line, flush=True)
    try:
        log_file = Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log"))
        with log_file.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def check_now() -> None:
    """Reads the latest release and stores it with the time of the check (also on failure, so a broken
    network is retried the next day, not on every page)."""
    data = read_cache()
    data["checked_at"] = int(time.time())
    try:
        r = httpx.get(_url(), timeout=10, follow_redirects=True,
                      headers={"Accept": "application/vnd.github+json", "User-Agent": "mosaic-digest"})
        r.raise_for_status()
        release = r.json()
        tag = str(release.get("tag_name") or "")
        if release.get("draft") or release.get("prerelease") or not parse_version(tag):
            data.pop("latest", None)
            data.pop("url", None)
        else:
            data["latest"] = tag
            data["url"] = str(release.get("html_url") or "")
    except (httpx.HTTPError, ValueError, AttributeError) as e:
        _log(f"new release check failed: {e}")
    _write_cache(data)


def _run_check() -> None:
    global _running
    try:
        check_now()
    finally:
        with _lock:
            _running = False


def refresh_if_due() -> None:
    """Starts a check in the background when the cache is older than a day (never waits)."""
    global _running
    if not enabled():
        return
    if time.time() - read_cache().get("checked_at", 0) < CHECK_EVERY_SECONDS:
        return
    with _lock:
        if _running:
            return
        _running = True
    threading.Thread(target=_run_check, name="update-check", daemon=True).start()


def status(current: str = config.APP_VERSION):
    """What the pages show: None, or the newer release (latest, current, url, dismissed, command)."""
    if not enabled():
        return None
    refresh_if_due()
    data = read_cache()
    latest = data.get("latest", "")
    if not is_newer(latest, current):
        return None
    version = ".".join(str(n) for n in parse_version(latest))
    return {"latest": version, "current": current, "url": data.get("url", ""),
            "dismissed": data.get("dismissed") == version, "command": UPDATE_COMMAND}


def dismiss(version: str) -> None:
    """Hides the dashboard banner until a release newer than this one."""
    if parse_version(version):
        data = read_cache()
        data["dismissed"] = ".".join(str(n) for n in parse_version(version))
        _write_cache(data)
