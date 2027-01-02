"""Data shared by the pages: feeds.json, subscriber folders and profiles (invariant 8), .env values, archives and delivery status."""
import contextlib
import datetime
import json
import os
import re
from pathlib import Path
from typing import Optional
from fastapi import HTTPException, Request
import config
import cron_utils
import config_check
import storage
import i18n
import settings_store
import state_db

LOG_FILE = Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log"))


@contextlib.contextmanager
def state():
    """Connection to the state database (issue #22: ui/state_db.py, shared with the worker). Damaged old JSON
    files set aside while importing them are logged at ERROR."""
    conn = state_db.connect(config.DATA_DIR)
    try:
        yield conn
    finally:
        conn.close()
        while state_db.PROBLEMS:
            storage._log(state_db.PROBLEMS.pop(0))

def ollama_url() -> str:
    """Ollama address seen from the UI: OLLAMA_URL of .env (same value as the generator)."""
    return settings_store.get("OLLAMA_URL", "http://host.docker.internal:11434").rstrip("/")


def load_feeds() -> dict:
    # First run: feeds.json (not versioned) is created from the feeds.example.json template
    example = config.DATA_DIR / "feeds.example.json"
    if not config.FEEDS_FILE.exists() and example.exists():
        storage.write_text_atomic(config.FEEDS_FILE, example.read_text(encoding="utf-8"))
    return storage.read_json(config.FEEDS_FILE)


def save_feeds(data: dict):
    storage.write_json_atomic(config.FEEDS_FILE, data)


# A subscriber folder name, as it may appear in a URL or a form: no ".", "/", "\" or other
# character that could leave users/ (user_dirname() only produces a-z 0-9 _ -).
USER_DIR_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")


def _confined(path: Path, root: Path) -> bool:
    """True when path, symbolic links resolved, is a direct child of root (resolved too)."""
    try:
        return path.resolve(strict=False).parent == root.resolve(strict=True)
    except OSError:
        return False


def _is_user_dir(d: Path) -> bool:
    """A real subscriber folder: valid name, a directory (not a symbolic link) holding profile.json,
    inside users/."""
    return (USER_DIR_RE.fullmatch(d.name) is not None and d.is_dir() and not d.is_symlink()
            and (d / "profile.json").is_file() and _confined(d, config.USERS_DIR))


def _resolve_user_dir(username: str) -> str:
    """Real folder name of an existing subscriber (name matched ignoring case).
    Anything else (unknown name, "..", a path, a symbolic link) gets a 404 before any file is touched:
    every route builds its paths from the value returned here."""
    if USER_DIR_RE.fullmatch(username or "") and config.USERS_DIR.is_dir():
        for d in config.USERS_DIR.iterdir():
            if d.name.lower() == username.lower() and _is_user_dir(d):
                return d.name
    raise HTTPException(status_code=404, detail="Subscriber not found")


def user_dirname(name: str) -> str:
    """Folder name of a subscriber (users/<folder>, archives/<folder>): lower case, accents removed,
    spaces as "_", only a-z 0-9 _ -."""
    import unicodedata
    ascii_name = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode()
    return re.sub(r"[^a-z0-9_-]", "", ascii_name.strip().lower().replace(" ", "_"))


def user_job_pending(dirname: str) -> bool:
    """True when a generation of this subscriber is triggered, queued or running (scheduler queue)."""
    if (config.DATA_DIR / f"generate-{dirname}").exists():
        return True
    q = queue_state()
    jobs = list(q.get("queue") or []) + ([q["running"]] if q.get("running") else [])
    return any((j.get("user") if isinstance(j, dict) else j) == dirname for j in jobs)


def _normalize_frequency(value) -> str:
    """'weekly' (ignoring case and spaces), or 'daily' for any other value.
    Same rule as tools/Invoke-MosaicScheduler.ps1: the form and the scheduler see the same frequency."""
    return "weekly" if str(value or "").strip().lower() == "weekly" else "daily"


def _clamp_highlights(value) -> int:
    """Number of highlights: bounded integer; config.HIGHLIGHTS_DEFAULT when missing or invalid."""
    try:
        n = int(value)
    except (TypeError, ValueError):
        return config.HIGHLIGHTS_DEFAULT
    return max(config.HIGHLIGHTS_MIN, min(config.HIGHLIGHTS_MAX, n))


def load_user(username: str) -> dict:
    dirname = _resolve_user_dir(username)
    profile_file = config.USERS_DIR / dirname / "profile.json"
    if not profile_file.exists():
        raise HTTPException(status_code=404, detail=f"User '{username}' not found")
    p = storage.read_json(profile_file)
    config.rename_profile_keys(p)   # old setting names, saved under the new ones at the next save (issue #19)
    p.setdefault("enabled", True)
    p.setdefault("max_per_cat", 6)
    p["highlights_max"] = _clamp_highlights(p.get("highlights_max"))
    p.setdefault("max_videos_per_cat", 3)
    p.setdefault("language", default_newsletter_language())
    p.setdefault("weather_enabled", False)
    p.setdefault("weather_city", "")
    p.setdefault("weather_country_code", "FR")
    p.setdefault("weather_units", "auto")
    p.setdefault("source_languages", [])
    p.setdefault("include_unknown_language", True)
    p.setdefault("weather_ephemeris", True)
    p.setdefault("weather_nameday", True)
    p.setdefault("weather_tides", False)
    p.setdefault("weather_tides_city", "")
    p.setdefault("categories", None)
    p.setdefault("delivery_time", "")
    p["frequency"] = _normalize_frequency(p.get("frequency"))
    p.setdefault("weekly_day", 5)
    p.setdefault("feed_overrides", {})
    return p


def save_user(username: str, data: dict):
    dirname = _resolve_user_dir(username)
    profile_file = config.USERS_DIR / dirname / "profile.json"
    storage.write_json_atomic(profile_file, data)


def read_env_value(key: str, default: str = "") -> str:
    """One setting of .env (see settings_store)."""
    return settings_store.get(key, default)


def default_newsletter_language() -> str:
    """Newsletter language for profiles without one: DEFAULT_LANGUAGE in .env, else English."""
    return (read_env_value("DEFAULT_LANGUAGE", "en") or "en").lower()


def list_users() -> list[dict]:
    users = []
    if not config.USERS_DIR.exists():
        return users
    for d in sorted(config.USERS_DIR.iterdir()):
        if _is_user_dir(d):
            try:
                p = load_user(d.name)
            except storage.DamagedFileError:
                continue   # logged by storage.read_json; its own page explains it (issue #15)
            p["_dirname"] = d.name  # real folder name, used in URLs
            p["_latest"] = latest_newsletter(d.name)
            users.append(p)
    return users


ARCHIVE_HTML_RE = re.compile(r"\d{4}-\d{2}-\d{2}(-digest)?\.html")


def queue_state() -> dict:
    """Scheduler queue {queue, running, running_since}, written by the worker (state database, issue #22)."""
    try:
        with state() as conn:
            return state_db.queue_get(conn, config.DATA_DIR / "queue.json")
    except Exception as exc:   # the interface keeps working: the queue only shows as empty
        storage._log(f"Scheduler queue unreadable: {exc}")
        return dict(state_db.QUEUE_DEFAULT)


def run_minutes(dirname: str) -> Optional[int]:
    """Minutes a generation of this subscriber should take, from the last ones (same estimate as the scheduler), None
    before the first one."""
    return _run_durations().get(dirname)


def run_costs(dirname: str) -> list:
    """What the last generations cost, for the time shown while the feeds are chosen (state_db.run_costs)."""
    try:
        with state() as conn:
            return state_db.run_costs(conn, dirname)
    except Exception as exc:
        storage._log(f"Past generations unreadable: {exc}")
        return []


def _run_durations() -> dict:
    try:
        with state() as conn:
            return state_db.run_durations(conn)
    except Exception as exc:
        storage._log(f"Past durations unreadable: {exc}")
        return {}


def ready_in_minutes(dirname: str) -> int:
    """Minutes until a newsletter asked for now is ready: the generation in progress ends first, then the requests
    made before, then this one (order of the scheduler queue)."""
    durations = _run_durations()
    minutes = lambda user: durations.get(user, cron_utils.DEFAULT_RUN_MINUTES)
    q = queue_state()
    total = minutes(dirname)
    running = q.get("running")
    if isinstance(running, dict):
        left = minutes(running.get("user"))
        try:
            since = datetime.datetime.strptime(str(q.get("running_since")), "%Y-%m-%dT%H:%M:%S")
            left -= int((datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) - since).total_seconds() // 60)
        except ValueError:
            pass
        left = max(1, left)
        if running.get("user") == dirname:
            return left   # already being made: the request adds nothing
        total += left
    for job in q.get("queue") or []:
        if isinstance(job, dict) and job.get("manual"):
            if job.get("user") == dirname:
                break
            total += minutes(job.get("user"))
    return total


def delivery_status(dirname: str) -> dict:
    """Delivery status written by the generator: {"2026-12-17": "sent" | "archived" | "failed"} (state database,
    issue #22; an old archives/<folder>/delivery.json is imported the first time)."""
    try:
        with state() as conn:
            return state_db.delivery_get(conn, dirname, config.DATA_DIR / "archives" / dirname / "delivery.json")
    except Exception as exc:
        storage._log(f"Delivery status of {dirname} unreadable: {exc}")
        return {}


def latest_newsletter(dirname: str):
    """Newest readable archive of a subscriber: {"file", "date", "digest", "status"} or None."""
    d = config.DATA_DIR / "archives" / dirname
    if not d.is_dir():
        return None
    files = sorted(f.name for f in d.glob("*.html") if ARCHIVE_HTML_RE.fullmatch(f.name))
    if not files:
        return None
    name = files[-1]
    stem = name[:-5]
    return {"file": name, "date": stem[:10], "digest": stem.endswith("-digest"),
            "status": delivery_status(dirname).get(stem, "")}


def category_names(feeds_data: dict) -> list[str]:
    return [c["name"] for c in feeds_data.get("categories", [])]


def unknown_categories(profile: dict, known: list[str]) -> list[str]:
    """Categories of a profile that feeds.json no longer has (deleted category, file edited by hand).
    Names compared ignoring case, as the generator does (issue #1)."""
    known_folded = {n.casefold() for n in known}
    return [c for c in (profile.get("categories") or []) if c and c.casefold() not in known_folded]


# ─── Source languages (issue #11) ─────────────────────────────────────────────
_LANG_CODE_RE = re.compile(r"^([a-z]{2,3})(?:[-_][a-z0-9]{2,8})*$")


def language_code(value) -> str:
    """"fr-FR", "en_GB", "zh-Hans" → "fr", "en", "zh"; anything else → "" (same rule as the generator)."""
    m = _LANG_CODE_RE.match(str(value or "").strip().lower())
    return m.group(1) if m else ""


def feed_language_value(value) -> str:
    """Language stored for a feed: a code, "auto" (detected per item by the AI) or "" (the feed's own)."""
    v = str(value or "").strip().lower()
    return "auto" if v == "auto" else language_code(v)


def source_language_options(feeds_data: dict, extra=()) -> dict:
    """Languages offered on the pages: the newsletter languages, then those declared by the feeds
    (and any already chosen), with their name when known, else their code."""
    names = {**config.LANGUAGES, **config.OTHER_SOURCE_LANGUAGES}
    options = dict(config.LANGUAGES)
    declared = [f.get("language", "") for c in feeds_data.get("categories", []) for f in c.get("feeds", [])]
    for code in [*declared, *extra]:
        code = language_code(code)
        if code and code not in options:
            options[code] = names.get(code, code)
    return options


def scoring_problems() -> list[dict]:
    """Newsletters of today or yesterday sent without scores or with partial scores (issue #28), from the scoring
    outcomes the generator records in the state database."""
    import datetime
    yesterday = (datetime.date.today() - datetime.timedelta(days=1)).isoformat()
    try:
        with state() as conn:
            rows = state_db.scoring_outcomes(conn, since=yesterday)
    except Exception as exc:
        storage._log(f"Scoring outcomes unreadable: {exc}")
        return []
    return [{"user": r["user"], "date": r["date"], "variant": r["variant"], "status": r["status"],
             "scored": r["scored"], "expected": r["expected"], "reason": r["reason"]}
            for r in rows if r["status"] in ("Missing", "Partial") and r["date"] <= datetime.date.today().isoformat()]


def _config_problems(request: Request, dirname: Optional[str] = None) -> list:
    """Problems of the configuration check (issue #21), in the language of the page."""
    lang = i18n.lang_of(request)
    found = config_check.check_all()["problems"]
    if dirname is not None:
        found = [p for p in found if p["user"] == dirname]
    return [dict(p, text=config_check.text(p, lang)) for p in found]
