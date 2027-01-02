"""Subscribers: creation, profile page, renaming, deletion, generation, reports, archives, execution history."""
import datetime
import json
import re
import shutil
from pathlib import Path
from typing import Optional
from urllib.parse import quote
from fastapi import APIRouter, Depends, Form, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, RedirectResponse, Response
import config
import cron_utils
import git_utils
import storage
import open_tracking
import settings_store
from i18n import t
from web import templates, verify
from core import (
    ARCHIVE_HTML_RE, LOG_FILE, USER_DIR_RE, _clamp_highlights, _config_problems, _confined,
    _normalize_frequency, _resolve_user_dir, category_names, default_newsletter_language,
    delivery_status, language_code, latest_newsletter, list_users, load_feeds, load_user,
    read_env_value, ready_in_minutes, run_costs, run_minutes, save_user, source_language_options, state, unknown_categories, user_dirname,
    user_job_pending,
)
import state_db

router = APIRouter()


def load_profile_description(username: str) -> str:
    profile_file = config.USERS_DIR / _resolve_user_dir(username) / "profile.json"
    if not profile_file.exists():
        return ""
    profile = storage.read_json(profile_file)
    return profile.get("description", "")


def save_profile_description(username: str, content: str):
    dirname = _resolve_user_dir(username)
    profile_file = config.USERS_DIR / dirname / "profile.json"
    if not profile_file.exists():
        return
    profile = storage.read_json(profile_file)
    profile["description"] = content
    storage.write_json_atomic(profile_file, profile)


def _extract_execution_logs(log_file_path: Path, timestamp_str: str) -> str:
    """Lines of one run, found by its scoring report name: from the "Start" banner before it to the "End" banner after it.
    Looks in the current log, then in the archived logs (newest first). [QUEUE] lines are left out."""
    anchor = f"scoring-{timestamp_str}.md"
    candidates = [log_file_path]
    archive_dir = config.DATA_DIR / "log-archives"
    if archive_dir.exists():
        candidates += sorted(archive_dir.glob("newsletter-*.log"), reverse=True)
    for f in candidates:
        try:
            if not f.exists():
                continue
            lines = f.read_text(encoding="utf-8", errors="ignore").splitlines()
        except OSError:
            continue
        hit = next((i for i in range(len(lines) - 1, -1, -1) if anchor in lines[i]), None)
        if hit is None:
            continue
        start = next((i for i in range(hit, -1, -1) if "════════ Start" in lines[i]), max(0, hit - 400))
        end = next((i for i in range(hit, len(lines)) if "════════ End" in lines[i]), hit)
        return "\n".join(l for l in lines[start:end + 1] if "[QUEUE]" not in l)
    return ""


def _build_execution_history(dirname: str) -> list:
    """Build merged execution history from reports and archives."""
    executions = {}
    reports_dir = config.USERS_DIR / dirname / "reports"
    if reports_dir.exists():
        for report_file in reports_dir.glob("scoring-*.md"):
            match = re.search(r'scoring-(\d{4}-\d{2}-\d{2}-\d{4,6})\.md', report_file.name)
            if match:
                timestamp = match.group(1)
                executions[timestamp] = {
                    'timestamp': timestamp,
                    'report_filename': report_file.name,
                    'has_report': True,
                    'has_archive': False,
                    'archive_filename': None,
                }
    archives_dir = config.DATA_DIR / "archives" / dirname
    deliveries = delivery_status(dirname)
    if archives_dir.exists():
        for archive_file in archives_dir.glob("*.html"):
            match = re.search(r'(\d{4}-\d{2}-\d{2})\.html', archive_file.name)
            if match:
                archive_date = match.group(1)
                for timestamp in executions:
                    if timestamp.startswith(archive_date):
                        executions[timestamp]['has_archive'] = True
                        executions[timestamp]['archive_filename'] = archive_file.name
                        executions[timestamp]['delivery'] = deliveries.get(archive_date, "")
                        break
    sorted_execs = sorted(
        executions.values(),
        key=lambda x: x['timestamp'],
        reverse=True
    )[:6]
    for exec_data in sorted_execs:
        timestamp = exec_data['timestamp']
        try:
            year, month, day, time_str = timestamp.split('-')
            # Handle both HHMM (4 chars) and HHmmss (6 chars) formats
            if len(time_str) == 4:
                hour, minute, second = time_str[:2], time_str[2:4], '00'
            else:
                hour, minute, second = time_str[:2], time_str[2:4], time_str[4:6]
            exec_data['display_time'] = f"{year}/{month}/{day} {hour}:{minute}:{second}"
        except ValueError:
            exec_data['display_time'] = timestamp
    return sorted_execs


@router.get("/users/new", response_class=HTMLResponse)
def new_user_page(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    all_cats = category_names(feeds_data)
    return templates.TemplateResponse(request, "user_new.html", {
        "request": request,
        "all_cats": all_cats,
        "languages": config.LANGUAGES,
        "description_max": config.PROFILE_DESCRIPTION_MAX,
        "version": config.APP_VERSION,
    })


def _invalid_time_msg(request: Request, value: str) -> str:
    return t(request, "Invalid delivery time: “{value}” (expected HH:MM, from 00:00 to 23:59). Nothing was saved.", value=value[:20])


@router.post("/users")
def create_user(
    request: Request,
    name: str = Form(...),
    email: str = Form(...),
    language: str = Form(""),
    max_per_cat: int = Form(6),
    max_videos_per_cat: int = Form(3),
    enabled: Optional[str] = Form(None),
    categories: list[str] = Form(default=[]),
    delivery_time: str = Form(""),
    description: str = Form(""),
    send_now: str = Form(""),
    next: str = Form(""),
    _=Depends(verify),
):
    name = name.strip()
    dirname = user_dirname(name)
    if not USER_DIR_RE.fullmatch(dirname):
        raise HTTPException(status_code=400, detail="Invalid user name")
    user_dir = config.USERS_DIR / dirname
    if user_dir.exists():
        raise HTTPException(status_code=400, detail=f"User '{dirname}' already exists")

    # Every value is checked before anything is written (issue #14)
    error_url = "/setup/5" if next.startswith("/setup/") else "/users/new"
    valid_time = cron_utils.parse_delivery_time(delivery_time)
    if valid_time is None:
        return RedirectResponse(f"{error_url}?toast={quote(_invalid_time_msg(request, delivery_time))}&toast_type=danger", status_code=303)
    description = description.replace("\r\n", "\n").strip()
    if len(description) > config.PROFILE_DESCRIPTION_MAX:
        msg = t(request, "Description too long: {n} characters (maximum {max}). Nothing was saved.", n=len(description), max=config.PROFILE_DESCRIPTION_MAX)
        return RedirectResponse(f"{error_url}?toast={quote(msg)}&toast_type=danger", status_code=303)

    feeds_data = load_feeds()
    all_cats = category_names(feeds_data)

    user_dir.mkdir(parents=True, exist_ok=True)

    profile = {
        "name": name,
        "email": email,
        "enabled": enabled == "on",
        "language": language if language in config.LANGUAGES else default_newsletter_language(),
        "max_per_cat": max(1, min(20, max_per_cat)),
        "max_videos_per_cat": max(0, min(10, max_videos_per_cat)),
        # Always the explicit list: the generator only uses the categories listed (null = none)
        "categories": [c for c in categories if c in all_cats],
        "delivery_time": valid_time,
        "description": description,
    }
    storage.write_json_atomic(user_dir / "profile.json", profile)

    git_utils.commit(
        f"feat(users): create user {name}",
        [f"users/{dirname}/profile.json"]
    )
    # The first subscriber is usually the administrator: their address gets the alerts (issue #28), unless one is set
    if not settings_store.is_set("ADMIN_EMAIL") and len(list_users()) == 1 and re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email.strip()):
        try:
            settings_store.set_values({"ADMIN_EMAIL": email.strip()})
        except ValueError:
            pass
    if profile["delivery_time"]:
        cron_utils.update_newsletter_cron(list_users())
    if send_now:
        (config.DATA_DIR / f"generate-{dirname}").write_text(dirname, encoding="utf-8")
    if next.startswith("/setup/"):
        return RedirectResponse(next, status_code=303)
    return RedirectResponse(f"/users/{dirname}", status_code=303)


@router.post("/users/{username}/delete")
def delete_user(request: Request, username: str, _=Depends(verify)):
    dirname = _resolve_user_dir(username)
    user_dir = config.USERS_DIR / dirname
    if not user_dir.exists():
        raise HTTPException(status_code=404, detail=f"User '{username}' not found")
    # Display name, read before deletion
    try:
        p = json.loads((user_dir / "profile.json").read_text(encoding="utf-8"))
        display_name = p.get("name", dirname)
    except Exception:
        display_name = dirname
    # Record the deleted files in git before removing the folder
    files_to_remove = [
        f"users/{dirname}/{f.name}" for f in user_dir.iterdir() if f.is_file()
    ]
    # Second guard, right before the deletion: only a folder directly inside users/
    if not _confined(user_dir, config.USERS_DIR) or user_dir.is_symlink():
        raise HTTPException(status_code=404, detail="Subscriber not found")
    shutil.rmtree(user_dir)
    with state() as conn:   # memory, digest cache and scoring outcome; delivery statuses stay with the archives
        state_db.delete_user(conn, dirname)
    git_utils.commit(
        f"feat(users): delete user {dirname}",
        files_to_remove if files_to_remove else [f"users/{dirname}"]
    )
    return RedirectResponse(f"/?toast={quote(t(request, 'User “{name}” deleted.', name=display_name))}&toast_type=warning", status_code=303)


@router.post("/users/{username}/rename")
def rename_user(request: Request, username: str, new_name: str = Form(...), _=Depends(verify)):
    """Changes the display name; the folders (users/, archives/) follow when the folder name changes."""
    old_dir = _resolve_user_dir(username)
    profile = load_user(username)
    new_name = new_name.strip()
    new_dir = user_dirname(new_name)
    def back(msg, kind="danger", target=old_dir):
        return RedirectResponse(f"/users/{target}?toast={quote(msg)}&toast_type={kind}", status_code=303)
    if not USER_DIR_RE.fullmatch(new_dir) or len(new_name) > 60:
        return back(t(request, "Invalid name: use letters or digits (60 characters at most)."))
    if new_dir != old_dir:
        if (config.USERS_DIR / new_dir).exists() or new_dir == "example":
            return back(t(request, "A subscriber already uses the folder “{dir}”.", dir=new_dir))
        if user_job_pending(old_dir):
            return back(t(request, "A generation of this subscriber is queued or running: rename it once it is finished."))
        old_archives = config.DATA_DIR / "archives" / old_dir
        new_archives = config.DATA_DIR / "archives" / new_dir
        if new_archives.exists():
            return back(t(request, "An archive folder “{dir}” already exists.", dir=new_dir))
        # Second guard, right before the move: both folders directly inside users/ and archives/
        archives_root = config.DATA_DIR / "archives"
        if not (_confined(config.USERS_DIR / old_dir, config.USERS_DIR)
                and _confined(config.USERS_DIR / new_dir, config.USERS_DIR)
                and (not old_archives.exists() or (_confined(old_archives, archives_root) and not old_archives.is_symlink()))
                and (not archives_root.exists() or _confined(new_archives, archives_root))):
            raise HTTPException(status_code=404, detail="Subscriber not found")
        (config.USERS_DIR / old_dir).rename(config.USERS_DIR / new_dir)
        if old_archives.exists():
            old_archives.rename(new_archives)
        # Old state files moved with the folders are imported under the new name; the database follows (issue #22)
        with state() as conn:
            state_db.rename_user(conn, old_dir, new_dir)
    old_name = profile.get("name", old_dir)
    profile["name"] = new_name
    save_user(new_dir, profile)
    cron_utils.update_newsletter_cron(list_users())
    git_utils.commit(f"feat(users): rename {old_dir} to {new_dir}", [f"users/{old_dir}", f"users/{new_dir}"])
    return back(t(request, "“{old}” renamed to “{new}”.", old=old_name, new=new_name), "success", new_dir)


@router.get("/users/{username}", response_class=HTMLResponse)
def user_page(username: str, request: Request, _=Depends(verify)):
    dirname = _resolve_user_dir(username)
    profile = load_user(username)
    feeds_data = load_feeds()
    profile_description = load_profile_description(username)

    # Start time shown in the page
    delivery_time = profile.get("delivery_time", "")
    start_time_display = ""
    measured_minutes = run_minutes(dirname)
    expected_minutes = measured_minutes or cron_utils.DEFAULT_RUN_MINUTES
    start = cron_utils.calc_start_time(delivery_time, expected_minutes) if delivery_time else None
    if start:
        start_time_display = "%02d:%02d" % start

    # Build cats_state for the feeds accordion
    all_cats_data = feeds_data.get("categories", [])
    enabled_cats = profile.get("categories") or []   # same reading as the generator
    order = profile.get("category_order") or []
    if order:   # as in the newsletter: the order chosen, then the other categories followed; those not followed last
        place = lambda name: (name not in enabled_cats, order.index(name) if name in order else len(order))
        all_cats_data = sorted(all_cats_data, key=lambda c: place(c["name"]))
    feed_overrides = profile.get("feed_overrides") or {}
    cats_state = []
    for cat in all_cats_data:
        cat_name = cat["name"]
        cat_enabled = cat_name in enabled_cats
        override_urls = set(feed_overrides.get(cat_name, []))
        feeds_state = []
        for feed in cat.get("feeds", []):
            checked = cat_enabled and (not override_urls or feed["url"] in override_urls)
            feeds_state.append({
                "name": feed["name"],
                "url": feed["url"],
                "checked": checked,
            })
        selected = sum(1 for f in feeds_state if f["checked"])
        cats_state.append({
            "name": cat_name,
            "emoji": cat.get("emoji", ""),
            "feeds": feeds_state,
            "selected": selected,
            "total": len(feeds_state),
        })

    # Run history (merged reports + archives)
    execution_history = _build_execution_history(dirname)

    # Count of articles seen today
    today_str = datetime.date.today().isoformat()
    seen_today_count = 0
    seen_total_count = 0
    try:
        with state() as conn:
            counts = state_db.seen_counts(conn, dirname, config.USERS_DIR / dirname / "seen_articles.json")
        seen_total_count, seen_today_count = counts["total"], counts["today"]
    except Exception as exc:
        storage._log(f"Article memory of {dirname} unreadable: {exc}")

    opens_stats = open_tracking.user_opens(username)

    return templates.TemplateResponse(request, "user.html", {
        "request": request,
        "profile": profile,
        "dirname": dirname,
        "cats_state": cats_state,
        "unknown_categories": unknown_categories(profile, [c["name"] for c in all_cats_data]),
        "config_problems": _config_problems(request, dirname),
        "source_language_options": source_language_options(load_feeds(), extra=profile.get("source_languages") or []),
        "languages": config.LANGUAGES,
        "version": config.APP_VERSION,
        "profile_description": profile_description,
        "profile_description_max": config.PROFILE_DESCRIPTION_MAX,
        "highlights_min": config.HIGHLIGHTS_MIN,
        "highlights_max_allowed": config.HIGHLIGHTS_MAX,
        "start_time_display": start_time_display,
        "run_minutes": expected_minutes,
        "start_note": t(request, "about {n} min of generation; earlier when other newsletters come first") if measured_minutes
                      else t(request, "{n} min planned until the first newsletter; earlier when other newsletters come first"),
        "past_runs": run_costs(dirname),
        "delivery_margin": cron_utils.DELIVERY_MARGIN_MINUTES,
        "execution_history": execution_history,
        "latest": latest_newsletter(dirname),
        "seen_today_count": seen_today_count,
        "seen_total_count": seen_total_count,
        "today_str": today_str,
        "opens_stats": opens_stats or {},
        "opens_unavailable": opens_stats is None,
        "or_scoring_model": profile.get("or_scoring_model", ""),
        "or_summaries_model": profile.get("or_summaries_model", ""),
        "or_enabled": profile.get("or_enabled", False),
        "or_provider": profile.get("or_provider", "openrouter"),
        "or_mode": profile.get("or_mode", "replace"),
        "openai_base_url": read_env_value("OPENAI_BASE_URL", ""),
    })


@router.post("/users/{username}")
def save_user_profile(
    request: Request,
    username: str,
    email: str = Form(...),
    enabled: Optional[str] = Form(None),
    max_per_cat: int = Form(6),
    highlights_max: int = Form(config.HIGHLIGHTS_DEFAULT),
    max_videos_per_cat: int = Form(3),
    language: str = Form(""),
    delivery_time: str = Form(""),
    feeds_selected: list[str] = Form(default=[]),
    category_order: list[str] = Form(default=[]),       # every category of the page, from top to bottom
    weather_enabled: Optional[str] = Form(None),
    weather_city: str = Form(""),
    weather_country_code: str = Form("FR"),
    weather_units: str = Form("auto"),
    source_languages: list[str] = Form(default=[]),
    source_languages_field: str = Form(""),
    include_unknown_language: Optional[str] = Form(None),
    weather_ephemeris: Optional[str] = Form(None),
    weather_nameday: Optional[str] = Form(None),
    weather_tides: Optional[str] = Form(None),
    weather_tides_city: str = Form(""),
    or_scoring_model: Optional[str] = Form(default=""),
    or_summaries_model: Optional[str] = Form(default=""),
    or_enabled: Optional[str] = Form(None),
    or_provider: str = Form("openrouter"),
    or_mode: str = Form("replace"),
    frequency: str = Form("daily"),
    weekly_day: int = Form(5),
    profile_description: Optional[str] = Form(None),   # same form since the page has one Save
    then: str = Form(""),                               # "generate": save, then generate at once
    _=Depends(verify),
):
    profile = load_user(username)
    feeds_data = load_feeds()
    valid_time = cron_utils.parse_delivery_time(delivery_time)   # checked before anything changes (issue #14)
    if valid_time is None:
        return RedirectResponse(f"/users/{username}?toast={quote(_invalid_time_msg(request, delivery_time))}&toast_type=danger#deliveryTimeInput", status_code=303)
    if profile_description is not None:
        # Browsers send line breaks as \r\n (2 characters) while the page counter counts one
        length = len(profile_description.replace("\r\n", "\n"))
        if length > config.PROFILE_DESCRIPTION_MAX:
            msg = t(request, "Description too long: {n} characters (maximum {max}). Nothing was saved.", n=length, max=config.PROFILE_DESCRIPTION_MAX)
            return RedirectResponse(f"/users/{username}?toast={quote(msg)}&toast_type=danger#description", status_code=303)
        profile["description"] = profile_description

    profile["email"] = email
    profile["enabled"] = enabled == "on"
    profile["max_per_cat"] = max(1, min(20, max_per_cat))
    profile["highlights_max"] = _clamp_highlights(highlights_max)
    profile["max_videos_per_cat"] = max(0, min(10, max_videos_per_cat))
    profile["language"] = language if language in config.LANGUAGES else default_newsletter_language()
    profile["delivery_time"] = valid_time

    # Rebuild feed_overrides and categories from feeds_selected ("CatName||url")
    feeds_by_cat: dict[str, list[str]] = {}
    for fv in feeds_selected:
        if "||" not in fv:
            continue
        cat_name, feed_url = fv.split("||", 1)
        feeds_by_cat.setdefault(cat_name, []).append(feed_url)

    all_feeds_per_cat = {
        cat["name"]: {f["url"] for f in cat.get("feeds", [])}
        for cat in feeds_data.get("categories", [])
    }
    all_cat_names = list(all_feeds_per_cat.keys())

    feed_overrides: dict = {}
    for cat_name, selected_urls in feeds_by_cat.items():
        if cat_name in all_feeds_per_cat:
            all_urls = all_feeds_per_cat[cat_name]
            if set(selected_urls) != all_urls:  # override only for a partial selection
                feed_overrides[cat_name] = selected_urls

    enabled_cats = list(feeds_by_cat.keys())
    # Always the explicit list: the generator only uses the categories listed (null = none),
    # so a category added later stays off until it is ticked
    profile["categories"] = [c for c in enabled_cats if c in all_cat_names]
    profile["feed_overrides"] = feed_overrides
    if category_order:
        order = [c for c in dict.fromkeys(category_order) if c in profile["categories"]]
        # The order of feeds.json is the default one: not written, so that it stays the default
        if order != [c for c in all_cat_names if c in order]:
            profile["category_order"] = order
        elif profile.get("category_order"):
            profile["category_order"] = None

    # Weather / daily info settings
    profile["weather_enabled"] = weather_enabled == "on"
    profile["weather_city"] = weather_city.strip()
    profile["weather_country_code"] = (weather_country_code.strip().upper() or "FR")[:2]
    profile["weather_units"] = weather_units if weather_units in ("auto", "metric", "imperial") else "auto"
    # Source languages (issue #11): only read from a form that has them (an unticked box sends nothing)
    if source_languages_field:
        profile["source_languages"] = list(dict.fromkeys(c for c in map(language_code, source_languages) if c))
        profile["include_unknown_language"] = include_unknown_language == "on"
    profile["weather_ephemeris"] = weather_ephemeris == "on"
    profile["weather_nameday"] = weather_nameday == "on"
    profile["weather_tides"] = weather_tides == "on"
    profile["weather_tides_city"] = weather_tides_city.strip()
    profile["or_scoring_model"] = (or_scoring_model or "").strip()
    profile["or_summaries_model"] = (or_summaries_model or "").strip()
    profile["or_enabled"] = or_enabled == "on"
    profile["or_provider"] = or_provider if or_provider in ("openrouter", "openai") else "openrouter"
    profile["or_mode"] = "compare" if or_mode == "compare" else "replace"
    profile["frequency"] = _normalize_frequency(frequency)
    profile["weekly_day"] = max(0, min(6, weekly_day))

    dirname = _resolve_user_dir(username)
    save_user(username, profile)
    cron_utils.update_newsletter_cron(list_users())

    git_utils.commit(
        f'feat(users): update profile {dirname} — lang={language}, max_per_cat={max_per_cat}',
        [f"users/{dirname}/profile.json"]
    )
    if then == "generate":
        (config.DATA_DIR / f"generate-{dirname}").write_text(dirname, encoding="utf-8")
        toast = "⚡ " + t(request, "Profile saved. Generation for {name} started — ready in ~{n} min.", name=profile.get("name", dirname), n=ready_in_minutes(dirname))
        return RedirectResponse(f"/users/{username}?toast={quote(toast)}&toast_type=info", status_code=303)
    return RedirectResponse(f"/users/{username}?toast={quote(t(request, 'Profile saved.'))}", status_code=303)


@router.post("/users/{username}/or_enabled")
def toggle_or_enabled(
    username: str,
    or_enabled: Optional[str] = Form(None),
    _=Depends(verify),
):
    profile = load_user(username)
    profile["or_enabled"] = or_enabled == "on"
    save_user(username, profile)
    git_utils.commit(
        f"fix(users): toggle or_enabled={profile['or_enabled']} for {username}",
        [f"users/{_resolve_user_dir(username)}/profile.json"],
    )
    from fastapi.responses import JSONResponse
    return JSONResponse({"or_enabled": profile["or_enabled"]})


@router.post("/users/{username}/generate")
def generate_now(
    request: Request,
    username: str,
    from_page: str = Form("user"),
    _=Depends(verify),
):
    dirname = _resolve_user_dir(username)
    user_dir = config.USERS_DIR / dirname
    if not user_dir.exists():
        raise HTTPException(status_code=404, detail=f"User '{username}' not found")
    trigger_file = config.DATA_DIR / f"generate-{dirname}"
    trigger_file.write_text(dirname, encoding="utf-8")
    # Display name for the toast
    display_name = dirname
    for u in list_users():
        if u.get("_dirname") == dirname:
            display_name = u.get("name", dirname)
            break
    toast = quote("⚡ " + t(request, "Generation for {name} started — ready in ~{n} min.", name=display_name, n=ready_in_minutes(dirname)))
    if from_page == "dashboard":
        return RedirectResponse(f"/?toast={toast}&toast_type=info", status_code=303)
    return RedirectResponse(f"/users/{username}?toast={toast}&toast_type=info", status_code=303)


@router.post("/users/{username}/seen/clear-today")
def clear_today_seen(request: Request, username: str, _=Depends(verify)):
    dirname = _resolve_user_dir(username)
    # The worker rewrites this file at the end of a generation: waiting avoids one write erasing the other (issue #15)
    if user_job_pending(dirname):
        raise HTTPException(status_code=409, detail=t(request, "A generation of this subscriber is queued or running: clear the memory once it is finished."))
    with state() as conn:
        return state_db.seen_clear_day(conn, dirname, legacy=config.USERS_DIR / dirname / "seen_articles.json")


@router.get("/users/{username}/reports/{filename}")
def download_report(username: str, filename: str, _=Depends(verify)):
    if not re.fullmatch(r"scoring-[\d-]+\.md", filename):
        raise HTTPException(status_code=400, detail="Invalid file name")
    dirname = _resolve_user_dir(username)
    report_path = config.USERS_DIR / dirname / "reports" / filename
    if not report_path.exists():
        raise HTTPException(status_code=404, detail="Report not found")
    return FileResponse(
        path=str(report_path),
        media_type="text/markdown; charset=utf-8",
        filename=filename,
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


def _validate_exec_timestamp(timestamp: str) -> tuple:
    """Validates YYYY-MM-DD-HHMM or YYYY-MM-DD-HHMMSS (the scoring report names) and returns (year, month, day, time_str)."""
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}-\d{4}(\d{2})?", timestamp):
        raise HTTPException(status_code=400, detail="Invalid timestamp")
    return tuple(timestamp.split('-'))


@router.get("/users/{username}/execution/{timestamp}/report")
def download_execution_report(username: str, timestamp: str, _=Depends(verify)):
    """Download execution report: YYYY-MM-DD-HHMM-ScoringReport-Username.md"""
    year, month, day, time_str = _validate_exec_timestamp(timestamp)
    dirname = _resolve_user_dir(username)
    report_path = config.USERS_DIR / dirname / "reports" / f"scoring-{timestamp}.md"
    if not report_path.exists():
        raise HTTPException(status_code=404, detail="Report not found")
    download_filename = f"{year}-{month}-{day}-{time_str}-ScoringReport-{dirname}.md"
    return FileResponse(
        path=str(report_path),
        media_type="text/markdown; charset=utf-8",
        filename=download_filename,
        headers={"Content-Disposition": f'attachment; filename="{download_filename}"'},
    )


@router.get("/users/{username}/execution/{timestamp}/logs")
def download_execution_logs(username: str, timestamp: str, _=Depends(verify)):
    """Download execution logs: YYYY-MM-DD-HHMM-GenerationLogs-Username.txt"""
    year, month, day, time_str = _validate_exec_timestamp(timestamp)
    dirname = _resolve_user_dir(username)
    logs_content = _extract_execution_logs(LOG_FILE, timestamp)
    if not logs_content:
        raise HTTPException(status_code=404, detail="No logs for this run")
    download_filename = f"{year}-{month}-{day}-{time_str}-GenerationLogs-{dirname}.txt"
    return Response(
        content=logs_content,
        media_type="text/plain; charset=utf-8",
        headers={"Content-Disposition": f'attachment; filename="{download_filename}"'},
    )


@router.get("/users/{username}/archives/{filename}")
def view_archive(username: str, filename: str, _=Depends(verify)):
    """Shows an archived newsletter in the browser (sent or not)."""
    if not ARCHIVE_HTML_RE.fullmatch(filename):
        raise HTTPException(status_code=400, detail="Invalid file name")
    dirname = _resolve_user_dir(username)
    archive_path = config.DATA_DIR / "archives" / dirname / filename
    if not archive_path.exists():
        raise HTTPException(status_code=404, detail="Archive not found")
    headers = {
        "Content-Security-Policy": "sandbox; default-src 'none'; img-src https: http: data:; style-src 'unsafe-inline'; font-src https: http: data:; base-uri 'none'; form-action 'none'",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
    }
    return HTMLResponse(archive_path.read_text(encoding="utf-8-sig", errors="replace"), headers=headers)


@router.post("/users/{username}/description")
def save_user_description(
    request: Request,
    username: str,
    profile_description: str = Form(...),
    _=Depends(verify),
):
    dirname = _resolve_user_dir(username)
    # Browsers send line breaks as \r\n (2 characters) while the page counter counts one
    length = len(profile_description.replace("\r\n", "\n"))
    if length > config.PROFILE_DESCRIPTION_MAX:
        msg = t(request, "Description too long: {n} characters (maximum {max}). Nothing was saved.", n=length, max=config.PROFILE_DESCRIPTION_MAX)
        return RedirectResponse(f"/users/{username}?toast={quote(msg)}&toast_type=danger#description", status_code=303)
    save_profile_description(username, profile_description)
    git_utils.commit(
        f'feat(users): update profile description {dirname}',
        [f"users/{dirname}/profile.json"]
    )
    return RedirectResponse(f"/users/{username}?toast={quote(t(request, 'Description saved.'))}#description", status_code=303)
