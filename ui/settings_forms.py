"""Values and checks shared by the Settings tabs and the setup wizard (same forms: templates/_settings_forms.html)."""
import datetime
import json
from fastapi import Request
import config
import i18n
import net
import settings_store
import update_check
from i18n import t
from core import category_names, default_newsletter_language, list_users, load_feeds, ollama_url
from llm_admin import INSTALL_SUGGESTIONS, LLM_PROVIDERS, MODEL_RECO, load_env_models, server_model_options


# Days of the administrator report (RUN_REPORT_DAYS), Monday first, with their label (translated in the page)
REPORT_DAYS = {"mon": "Mon", "tue": "Tue", "wed": "Wed", "thu": "Thu", "fri": "Fri", "sat": "Sat", "sun": "Sun"}

def _example_feeds() -> dict:
    f = config.DATA_DIR / "feeds.example.json"
    try:
        return json.loads(f.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {"categories": []}


TZ_AREAS = ("Europe", "America", "Africa", "Asia", "Australia", "Pacific", "Atlantic", "Indian", "Antarctica")


def timezone_groups(request: Request, current: str) -> list:
    """Time zones for a drop-down list: [(area label, [(zone, "City (UTC+01:00)"), …]), …],
    grouped by continent, with today's offset (daylight saving time included)."""
    import zoneinfo
    now = datetime.datetime.now(datetime.timezone.utc)
    names = {"Europe": t(request, "Europe"), "America": t(request, "Americas"), "Africa": t(request, "Africa"),
             "Asia": t(request, "Asia"), "Australia": t(request, "Australia"), "Pacific": t(request, "Pacific"),
             "Atlantic": t(request, "Atlantic"), "Indian": t(request, "Indian Ocean"), "Antarctica": t(request, "Antarctica")}
    groups = {a: [] for a in TZ_AREAS}
    other = [("UTC", "UTC (UTC+00:00)")]
    for tz in zoneinfo.available_timezones():
        area, _, city = tz.partition("/")
        if area not in groups or not city:
            continue
        off = now.astimezone(zoneinfo.ZoneInfo(tz)).utcoffset() or datetime.timedelta(0)
        minutes = int(off.total_seconds() // 60)
        sign = "+" if minutes >= 0 else "-"
        label = f"{city.replace('_', ' ').replace('/', ' / ')} (UTC{sign}{abs(minutes) // 60:02d}:{abs(minutes) % 60:02d})"
        groups[area].append((tz, label))
    known = {tz for items in groups.values() for tz, _ in items} | {"UTC"}
    if current and current not in known:
        other.append((current, current))
    result = [(names[a], sorted(groups[a], key=lambda x: x[1])) for a in TZ_AREAS if groups[a]]
    return result + [(t(request, "Other"), other)]


def saved_server_models() -> list:
    """Models offered by the saved server (empty when unreachable)."""
    provider = load_env_models()["DEFAULT_SCORING_PROVIDER"]
    return server_model_options(provider) if provider in LLM_PROVIDERS else []


def current_settings(request: Request, server_models: list | None = None) -> dict:
    """Everything the shared settings forms show (secrets: only whether they are set). `server_models`: the result of
    `saved_server_models()` when the caller already has it."""
    import zoneinfo
    get = settings_store.get
    models = load_env_models()
    provider = models["DEFAULT_SCORING_PROVIDER"]
    if server_models is None:
        server_models = net.within(saved_server_models, default=[])
    ui_lang = i18n.lang_of(request)
    example = _example_feeds()
    feeds = load_feeds() if (config.FEEDS_FILE.exists() or (config.DATA_DIR / "feeds.example.json").exists()) else {"categories": []}
    return {
        "ui_language": i18n.lang_of(request) if not get("UI_LANGUAGE", "") else get("UI_LANGUAGE", "en"),
        "default_language": default_newsletter_language(),
        "languages": config.LANGUAGES,
        "timezone": get("MOSAIC_TIMEZONE", "Europe/Paris"),
        "timezone_default": not settings_store.read_all().get("MOSAIC_TIMEZONE"),
        "timezone_groups": timezone_groups(request, get("MOSAIC_TIMEZONE", "Europe/Paris")),
        "update_check": update_check.enabled(),
        "username": settings_store.username(),
        "password_mode": settings_store.password_mode(),
        "provider": provider if provider in LLM_PROVIDERS else "ollama",
        "model_scoring": models["OLLAMA_MODEL_SCORING"],
        "model_summaries": models["OLLAMA_MODEL_SUMMARIES"],
        "server_models": server_models,
        # Wizard: the provider cards start unchecked until the AI step was saved once
        "provider_chosen": bool(settings_store.read_all().get("DEFAULT_SCORING_PROVIDER")) or settings_store.get_bool("SETUP_COMPLETED"),
        "model_reco": MODEL_RECO,
        "install_suggestions": INSTALL_SUGGESTIONS,
        "ollama_url": ollama_url(),
        "openai_base_url": get("OPENAI_BASE_URL"),
        "openai_key_set": settings_store.is_set("OPENAI_API_KEY"),
        "openrouter_key_set": settings_store.is_set("OPENROUTER_API_KEY"),
        "num_thread": settings_store.get_int("OLLAMA_NUM_THREAD", 0),
        "num_ctx_scoring": settings_store.get_int("OLLAMA_NUM_CTX_SCORING", 48000),
        "num_ctx_summaries": settings_store.get_int("OLLAMA_NUM_CTX_SUMMARIES", 20480),
        # Items per scoring call and new attempts of each pass (issue #50)
        "llm_calls": {k: settings_store.get_int(k, d) for k, (d, _lo, _hi) in config.LLM_CALL_LIMITS.items()},
        "llm_call_limits": config.LLM_CALL_LIMITS,
        "score_offset": settings_store.get_int("SCORE_OFFSET", config.SCORE_OFFSET_LIMITS[0]),
        "score_offset_limits": config.SCORE_OFFSET_LIMITS,
        # Fast mode = no reasoning, one switch per pass (default: reasoning on)
        "fast_scoring": get("OLLAMA_THINK_SCORING").lower() == "false",
        "fast_summaries": get("OLLAMA_THINK_SUMMARIES").lower() == "false",
        "smtp_host": get("SMTP_HOST"),
        "smtp_port": get("SMTP_PORT", "587"),
        "smtp_security": get("SMTP_SECURITY", "starttls"),
        "smtp_user": get("SMTP_USER"),
        "smtp_password_set": settings_store.is_set("SMTP_PASSWORD"),
        "mail_from": get("MAIL_FROM"),
        "mail_from_name": get("MAIL_FROM_NAME", "Mosaic"),
        "admin_email": get("ADMIN_EMAIL"),
        # Report of the newsletters for the administrator (issue #29)
        "run_report": get("RUN_REPORT").strip().lower() in ("true", "1", "yes", "on"),
        "run_report_days": [d for d in get("RUN_REPORT_DAYS").lower().replace(";", ",").split(",") if d.strip()] or list(REPORT_DAYS),
        "run_report_time": get("RUN_REPORT_TIME") or "07:30",
        "report_days": REPORT_DAYS,
        "ui_url": get("UI_URL"),
        "msmtp_account": get("MSMTP_ACCOUNT"),
        "mail_ready": bool(get("SMTP_HOST") or get("MSMTP_ACCOUNT")),
        "example_categories": [
            {"name": c["name"], "emoji": c.get("emoji", ""), "count": len(c.get("feeds", [])),
             "label": (c.get("labels") or {}).get(ui_lang, c["name"])}
            for c in example.get("categories", [])
        ],
        "example_feed_count": sum(len(c.get("feeds", [])) for c in example.get("categories", [])),
        "feeds_custom": config.FEEDS_FILE.exists() and feeds != example and bool(feeds.get("categories")),
        "feeds_cat_count": len(feeds.get("categories", [])),
        "feeds_count": sum(len(c.get("feeds", [])) for c in feeds.get("categories", [])),
        "categories": category_names(feeds),
        "subscribers": [u.get("name", u["_dirname"]) for u in list_users()],
        "description_max": config.PROFILE_DESCRIPTION_MAX,
    }


def password_error(request: Request, password: str, password2: str) -> str:
    if len(password) < 10:
        return t(request, "The password needs 10 characters at least.")
    if password != password2:
        return t(request, "The two passwords differ.")
    return ""
