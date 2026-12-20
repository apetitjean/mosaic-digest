"""Configuration check (issue #21): feeds.json and every users/<n>/profile.json.

Each problem has a level: ERROR when the subscriber will receive nothing (or a page would fail), WARN when a
value is ignored or replaced by its default. The rules follow the forms and the generator
(cron_utils.parse_delivery_time, PROFILE_DESCRIPTION_MAX, the categories compared ignoring case, Get-ModelVariant).
A paused subscriber (enabled false) is not checked, except a damaged file.

check_all() reads a few small files: the dashboard runs it at each display. log_startup() writes the summary
and one line per problem in the shared log when the interface starts."""
import datetime
import os
import re
from pathlib import Path
from typing import Dict, List, Optional

import config
import cron_utils
import i18n
import settings_store
import storage

USER_DIR_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")
EMAIL_RE = re.compile(r"[^@\s]+@[^@\s]+\.[^@\s]+")

# English text = translation key (ui/locales/fr.json), placeholders filled with str.format
MESSAGES = {
    "feeds_damaged":   ("ERROR", "feeds.json is damaged ({reason}): no newsletter can be made"),
    "feeds_missing":   ("ERROR", "feeds.json is missing: no newsletter can be made"),
    "profile_damaged": ("ERROR", "profile.json is damaged ({reason}): this subscriber receives nothing"),
    "email_missing":   ("ERROR", "No e-mail address: the newsletter cannot be sent"),
    "email_invalid":   ("ERROR", "E-mail address “{value}” does not look valid: the newsletter cannot be sent"),
    "time_invalid":    ("ERROR", "Delivery time “{value}” is invalid (HH:MM, from 00:00 to 23:59): no newsletter is scheduled"),
    "time_empty":      ("WARN",  "No delivery time: newsletters are only made with “Generate now”"),
    "no_categories":   ("ERROR", "No category chosen: the newsletter is empty"),
    "cats_all_unknown": ("ERROR", "None of its categories is in feeds.json ({names}): the newsletter is empty"),
    "cats_some_unknown": ("WARN", "Categories missing from feeds.json, ignored: {names}"),
    "language_unknown": ("WARN", "Unknown newsletter language “{value}”: the default language is used"),
    "frequency_unknown": ("WARN", "Unknown frequency “{value}”: daily is used"),
    "weekly_day_invalid": ("ERROR", "Day of the weekly newsletter “{value}” is invalid (0 = Monday … 6 = Sunday)"),
    "threshold_invalid": ("WARN", "Score threshold “{value}” is not a whole number from 1 to 10"),
    "description_long": ("WARN", "Description of {n} characters, above the limit of {max}"),
    "or_no_model":      ("WARN", "Other models are on without a scoring model: the global models are used"),
    "or_no_key":        ("ERROR", "Other models use OpenRouter but OPENROUTER_API_KEY is empty: the newsletter will fail"),
    "old_names":        ("WARN",  "Old setting names, still read, renamed at the next start of the worker: {names}"),
}


def _problem(user: str, code: str, **params) -> dict:
    level, _ = MESSAGES[code]
    return {"level": level, "user": user, "code": code, "params": params}


def text(problem: dict, lang: str = "en") -> str:
    """The message of a problem in the interface language (English in the log)."""
    return i18n.gettext(lang, MESSAGES[problem["code"]][1], **problem["params"])


def _short(value, limit: int = 40) -> str:
    s = "" if value is None else str(value)
    return s if len(s) <= limit else s[:limit] + "…"


def check_profile(dirname: str, p: dict, known_categories: Optional[List[str]]) -> List[dict]:
    out: List[dict] = []
    if p.get("enabled") is False:
        return out
    email = (p.get("email") or "").strip()
    if not email:
        out.append(_problem(dirname, "email_missing"))
    elif not all(EMAIL_RE.fullmatch(a.strip()) for a in email.split(",") if a.strip()):
        out.append(_problem(dirname, "email_invalid", value=_short(email)))
    raw_time = p.get("delivery_time") or ""
    if cron_utils.parse_delivery_time(str(raw_time)) is None:
        out.append(_problem(dirname, "time_invalid", value=_short(raw_time, 20)))
    elif not raw_time:
        out.append(_problem(dirname, "time_empty"))
    cats = [c for c in (p.get("categories") or []) if c]
    if not cats:
        out.append(_problem(dirname, "no_categories"))
    elif known_categories is not None:
        known = {c.casefold() for c in known_categories}
        unknown = [c for c in cats if str(c).casefold() not in known]
        if unknown and len(unknown) == len(cats):
            out.append(_problem(dirname, "cats_all_unknown", names=", ".join(map(str, unknown))))
        elif unknown:
            out.append(_problem(dirname, "cats_some_unknown", names=", ".join(map(str, unknown))))
    lang = p.get("language")
    if lang and lang not in config.LANGUAGES:
        out.append(_problem(dirname, "language_unknown", value=_short(lang, 20)))
    freq = str(p.get("frequency") or "daily").strip().lower()
    if freq not in ("daily", "weekly"):
        out.append(_problem(dirname, "frequency_unknown", value=_short(p.get("frequency"), 20)))
    if freq == "weekly" and p.get("weekly_day") not in (None, ""):
        wd = p.get("weekly_day")
        if isinstance(wd, bool) or not re.fullmatch(r"[0-6]", str(wd).strip()):
            out.append(_problem(dirname, "weekly_day_invalid", value=_short(wd, 20)))
    thr = p.get("score_threshold")
    if thr is not None and (isinstance(thr, bool) or not re.fullmatch(r"\d{1,2}", str(thr).strip()) or not 1 <= int(str(thr).strip()) <= 10):
        out.append(_problem(dirname, "threshold_invalid", value=_short(thr, 20)))
    desc = p.get("description") or ""
    if len(str(desc)) > config.PROFILE_DESCRIPTION_MAX:
        out.append(_problem(dirname, "description_long", n=len(str(desc)), max=config.PROFILE_DESCRIPTION_MAX))
    if p.get("or_enabled"):
        if not p.get("or_scoring_model"):
            out.append(_problem(dirname, "or_no_model"))
        elif (p.get("or_provider") or "openrouter") not in ("openai",) and not settings_store.get("OPENROUTER_API_KEY"):
            out.append(_problem(dirname, "or_no_key"))
    return out


def check_all() -> Dict:
    """{"subscribers": n, "problems": [...]} for the whole install."""
    problems: List[dict] = []
    known: Optional[List[str]] = None
    try:
        feeds = storage.read_json(config.FEEDS_FILE)
        known = [c.get("name") for c in (feeds.get("categories") or []) if isinstance(c, dict) and c.get("name")]
    except FileNotFoundError:
        if not (config.DATA_DIR / "feeds.example.json").exists():
            problems.append(_problem("", "feeds_missing"))
    except storage.DamagedFileError as e:
        problems.append(_problem("", "feeds_damaged", reason=_short(e.reason, 80)))
    count = 0
    users_dir = config.USERS_DIR
    for d in sorted(users_dir.iterdir()) if users_dir.is_dir() else []:
        if not (USER_DIR_RE.fullmatch(d.name) and d.is_dir() and not d.is_symlink() and (d / "profile.json").is_file()):
            continue
        count += 1
        try:
            p = storage.read_json(d / "profile.json")
        except storage.DamagedFileError as e:
            problems.append(_problem(d.name, "profile_damaged", reason=_short(e.reason, 80)))
            continue
        except OSError:
            continue
        if isinstance(p, dict):
            renamed = config.rename_profile_keys(p)   # checked with the names the generator reads (issue #19)
            if renamed:
                problems.append(_problem(d.name, "old_names", names=", ".join(renamed)))
            problems.extend(check_profile(d.name, p, known))
    old_env = settings_store.old_names()
    if old_env:
        problem = _problem("", "old_names", names=", ".join(f"{o} → {config.RENAMED_ENV_KEYS[o]}" for o in old_env))
        problem["where"] = ".env"
        problems.append(problem)
    return {"subscribers": count, "problems": problems}


def for_user(dirname: str) -> List[dict]:
    return [p for p in check_all()["problems"] if p["user"] == dirname]


def _log(level: str, message: str) -> None:
    line = f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} [{level}] [CHECK] {message}"
    print(line, flush=True)
    try:
        with Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log")).open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def log_startup() -> None:
    """Summary and one line per problem in the shared log; with LOG_LEVEL=DEBUG, one OK line per subscriber."""
    try:
        result = check_all()
    except Exception as e:   # the check never stops the interface from starting
        _log("ERROR", f"Configuration check failed: {e}")
        return
    problems = result["problems"]
    _log("INFO", f"Configuration check: {result['subscribers']} subscriber(s), {len(problems)} problem(s)")
    for p in problems:
        _log(p["level"], f"{p.get('where') or p['user'] or 'feeds.json'}: {text(p)}")
    if str(settings_store.get("LOG_LEVEL") or "").strip().lower() == "debug":
        with_problems = {p["user"] for p in problems}
        for d in sorted(config.USERS_DIR.iterdir()) if config.USERS_DIR.is_dir() else []:
            if (d / "profile.json").is_file() and d.name not in with_problems:
                _log("DEBUG", f"{d.name}: OK")
