"""Settings page: general, security, AI engine, models, thresholds, context sizes, prompts, e-mail."""
import re
from pathlib import Path
from typing import Optional
from urllib.parse import quote
from fastapi import APIRouter, Depends, Form, HTTPException, Request
from fastapi.responses import HTMLResponse, RedirectResponse
import config
import git_utils
import net
import sessions
import storage
import i18n
import settings_store
import settings_forms
from i18n import t
from web import templates, verify
from core import list_users, load_user, read_env_value, save_user
from llm_admin import (
    LLM_PROVIDERS, _PULLS, fast_mode_updates, get_available_models, get_openai_models, load_env_models,
    load_env_thresholds, ollama_model_sets_ctx, ollama_model_size, save_env_models, save_env_thresholds, scoring_models_by_size,
    server_target, start_model_pull, test_llm_connection, test_server_connection,
)
from settings_forms import current_settings, password_error

router = APIRouter()


def prompt_languages() -> list[str]:
    """Languages that have their own prompt set (prompts/<lang>/), English first."""
    langs = []
    if config.PROMPTS_DIR.exists():
        langs = sorted(d.name for d in config.PROMPTS_DIR.iterdir() if d.is_dir() and re.fullmatch(r"[a-z]{2}", d.name))
    if "en" in langs:
        langs.remove("en")
    return ["en"] + langs


def prompt_path(kind: str, lang: str) -> Path:
    if kind not in config.PROMPT_FILES or lang not in prompt_languages():
        raise HTTPException(status_code=400, detail="Unknown prompt")
    return config.PROMPTS_DIR / lang / config.PROMPT_FILES[kind]


def load_prompt(kind: str, lang: str) -> str:
    p = prompt_path(kind, lang)
    return p.read_text(encoding="utf-8") if p.exists() else ""


def save_prompt(kind: str, lang: str, content: str):
    p = prompt_path(kind, lang)
    p.parent.mkdir(parents=True, exist_ok=True)
    storage.write_text_atomic(p, content.replace("\r\n", "\n"))


@router.get("/settings", response_class=HTMLResponse)
def settings_page(request: Request, plang: str = "", _=Depends(verify)):
    langs = prompt_languages()
    if plang not in langs:
        ui = i18n.lang_of(request)
        plang = ui if ui in langs else langs[0]
    env_models = load_env_models()
    env_thresholds = load_env_thresholds()
    available_models, openai_models, server_models = net.together(
        get_available_models, get_openai_models, settings_forms.saved_server_models, default=[])
    users = list_users()
    users_thresholds = [
        {
            "name": u["_dirname"],
            "score_threshold": u.get("score_threshold"),
            "min_articles_kept": u.get("min_articles_kept"),
        }
        for u in users
    ]
    return templates.TemplateResponse(request, "settings.html", {
        "request": request,
        "prompt_lang": plang,
        "prompt_languages": langs,
        "scoring_prompt": load_prompt("scoring", plang),
        "summaries_prompt": load_prompt("summaries", plang),
        "highlights_prompt": load_prompt("highlights", plang),
        "digest_prompt": load_prompt("digest", plang),
        "scoring_provider": env_models["DEFAULT_SCORING_PROVIDER"],
        "model_scoring": env_models["OLLAMA_MODEL_SCORING"],
        "summaries_provider": env_models["DEFAULT_SUMMARIES_PROVIDER"],
        "model_summaries": env_models["OLLAMA_MODEL_SUMMARIES"],
        "available_models": available_models,
        "openai_models": openai_models,
        "openai_base_url": read_env_value("OPENAI_BASE_URL", ""),
        "default_score_threshold": env_thresholds["DEFAULT_SCORE_THRESHOLD"],
        "default_min_articles_kept": env_thresholds["DEFAULT_MIN_ARTICLES_KEPT"],
        "users_thresholds": users_thresholds,
        "scoring_models": scoring_models_by_size(users),
        "users_offsets": [{"name": u.get("name") or u["_dirname"], "offset": u["score_offset"]}
                          for u in users if isinstance(u.get("score_offset"), int)],
        "s": current_settings(request, server_models),
        "version": config.APP_VERSION,
    })


@router.post("/settings/prompt/{kind}")
def save_settings_prompt(
    request: Request,
    kind: str,
    plang: str = Form(...),
    content: str = Form(...),
    _=Depends(verify),
):
    save_prompt(kind, plang, content)
    git_utils.commit(
        f"feat(prompt): update {plang}/{config.PROMPT_FILES[kind]}",
        [f"prompts/{plang}/{config.PROMPT_FILES[kind]}"]
    )
    msg = quote(t(request, "Prompt saved."))
    return RedirectResponse(f"/settings?plang={plang}&toast={msg}#{kind}", status_code=303)


@router.post("/settings/context")
def save_settings_context(
    request: Request,
    num_ctx_scoring: int = Form(48000),
    num_ctx_summaries: int = Form(20480),
    _=Depends(verify),
):
    values = {"scoring": max(0, min(262144, num_ctx_scoring)), "summaries": max(0, min(262144, num_ctx_summaries))}
    settings_store.set_values({"OLLAMA_NUM_CTX_SCORING": str(values["scoring"]), "OLLAMA_NUM_CTX_SUMMARIES": str(values["summaries"])})
    # 0 = the model's own setting: harmful when the model's Modelfile sets no context (Ollama's small default then cuts the text)
    env = load_env_models()
    risky = [env[f"OLLAMA_MODEL_{p.upper()}"] for p in ("scoring", "summaries")
             if values[p] == 0 and env[f"DEFAULT_{p.upper()}_PROVIDER"] == "ollama"
             and ollama_model_sets_ctx(env[f"OLLAMA_MODEL_{p.upper()}"]) is False]
    if risky:
        msg = t(request, "Saved, but {models} sets no context in its Modelfile: with 0, Ollama will cut the text and the newsletter will degrade. Put back 48000 / 20480.", models=", ".join(dict.fromkeys(risky)))
        return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type=warning#context", status_code=303)
    return RedirectResponse(f"/settings?toast={quote(t(request, 'Context sizes saved.'))}&toast_type=success#context", status_code=303)


@router.post("/settings/score-offset")
def save_settings_score_offset(request: Request, score_offset: int = Form(...), _=Depends(verify)):
    """Points added to every score, for every subscriber without its own score_offset. Out of the limits: not saved."""
    _default, low, high = config.SCORE_OFFSET_LIMITS
    if not low <= score_offset <= high:
        msg = t(request, "Not saved: the points added to the scores must be between {low} and {high}.", low=low, high=high)
        return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type=danger#offset", status_code=303)
    settings_store.set_values({"SCORE_OFFSET": str(score_offset)})
    msg = t(request, "Points added to the scores saved.")
    return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type=success#offset", status_code=303)


@router.post("/settings/calls")
def save_settings_calls(
    request: Request,
    scoring_batch_size: int = Form(...),
    scoring_retries: int = Form(...),
    summary_retries: int = Form(...),
    highlights_retries: int = Form(...),
    _=Depends(verify),
):
    """Items per scoring call and new attempts of each pass (issue #50). A value outside its limits: nothing is saved."""
    values = {"SCORING_BATCH_SIZE": scoring_batch_size, "SCORING_RETRIES": scoring_retries,
              "SUMMARY_RETRIES": summary_retries, "HIGHLIGHTS_RETRIES": highlights_retries}
    for key, value in values.items():
        _default, low, high = config.LLM_CALL_LIMITS[key]
        if low <= value <= high or (key == "SCORING_BATCH_SIZE" and value == 0):
            continue
        msg = (t(request, "Not saved: the batch size must be 0 or between {low} and {high}.", low=low, high=high) if key == "SCORING_BATCH_SIZE"
               else t(request, "Not saved: the number of new attempts must be between {low} and {high}.", low=low, high=high))
        return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type=danger#calls", status_code=303)
    settings_store.set_values({k: str(v) for k, v in values.items()})
    msg, kind = t(request, "Batches and new attempts saved."), "success"
    small = scoring_models_by_size(list_users())["small"]
    if small and (scoring_batch_size == 0 or scoring_batch_size > 40):
        msg = t(request, "Saved, but {models} is a small model: with batches of more than 40, it may give nearly the same low score to everything.", models=", ".join(small))
        kind = "warning"
    return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type={kind}#calls", status_code=303)


@router.post("/settings/models")
def save_settings_models(
    request: Request,
    scoring_provider: str = Form("ollama"),
    model_scoring: str = Form(...),
    summaries_provider: str = Form("ollama"),
    model_summaries: str = Form(...),
    fast_scoring: str = Form(""),
    fast_summaries: str = Form(""),
    fast_fields: str = Form(""),
    _=Depends(verify),
):
    if scoring_provider.strip() not in LLM_PROVIDERS or summaries_provider.strip() not in LLM_PROVIDERS:
        raise HTTPException(status_code=400, detail="Unknown provider")
    save_env_models(scoring_provider.strip(), model_scoring.strip(), summaries_provider.strip(), model_summaries.strip())
    if fast_fields:
        settings_store.set_values(fast_mode_updates(bool(fast_scoring), bool(fast_summaries)))
    return RedirectResponse(
        f"/settings?toast={quote(t(request, 'AI models saved.'))}&toast_type=success#models",
        status_code=303
    )


@router.post("/settings/test-llm")
def settings_test_llm(
    request: Request,
    provider: str = Form("ollama"),
    model: str = Form(""),
    url: str = Form(""),
    key: str = Form(""),
    _=Depends(verify),
):
    from fastapi.responses import JSONResponse
    return JSONResponse(test_llm_connection(request, provider.strip(), model, url, key))


@router.post("/settings/test-server")
def settings_test_server(
    request: Request,
    provider: str = Form("ollama"),
    url: str = Form(""),
    key: str = Form(""),
    _=Depends(verify),
):
    from fastapi.responses import JSONResponse
    return JSONResponse(test_server_connection(request, provider.strip(), url, key))


@router.post("/settings/ollama-pull")
def settings_ollama_pull(request: Request, url: str = Form(""), model: str = Form(""), _=Depends(verify)):
    """Installs a model on the Ollama server typed in the form (download followed by /status)."""
    from fastapi.responses import JSONResponse
    model = model.strip()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,120}", model):
        return JSONResponse({"ok": False, "message": t(request, "Invalid model name.")})
    if url.strip() and not re.match(r"https?://", url.strip()):
        return JSONResponse({"ok": False, "message": t(request, "An address must start with http:// or https://")})
    base, _k = server_target("ollama", url)
    start_model_pull(base, model)
    return JSONResponse({"ok": True, "message": t(request, "Download of {model} started.", model=model)})


@router.get("/settings/ollama-pull/size")
def settings_ollama_pull_size(model: str = "", _=Depends(verify)):
    """Download size announced before an install (asked for confirmation)."""
    from fastapi.responses import JSONResponse
    model = model.strip()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,120}", model):
        return JSONResponse({"model": model, "size": None})
    return JSONResponse({"model": model, "size": ollama_model_size(model)})


@router.get("/settings/ollama-pull/status")
def settings_ollama_pull_status(request: Request, url: str = "", model: str = "", _=Depends(verify)):
    from fastapi.responses import JSONResponse
    base, _k = server_target("ollama", url)
    state = _PULLS.get((base, model.strip()))
    if not state:
        return JSONResponse({"model": model, "running": False, "done": False, "error": "", "status": "", "completed": 0, "total": 0})
    state = dict(state)
    if state.get("disk_full"):
        # Mosaic cannot see the disk of the Ollama server (no API for it): say it plainly when Ollama reports it
        state["error"] = t(request, "The disk of the Ollama server is full: free some space on it (ollama rm <model> on that server), then try again.") + f" ({state['error']})"
    return JSONResponse(state)


@router.post("/settings/thresholds")
def save_settings_thresholds(
    request: Request,
    score_threshold: int = Form(...),
    min_articles_kept: int = Form(...),
    _=Depends(verify),
):
    score_threshold = max(1, min(10, score_threshold))
    min_articles_kept = max(1, min(10, min_articles_kept))
    save_env_thresholds(score_threshold, min_articles_kept)
    return RedirectResponse(
        f"/settings?toast={quote(t(request, 'Default thresholds saved.'))}&toast_type=success#thresholds",
        status_code=303
    )


@router.post("/settings/thresholds/{username}")
def save_user_threshold(
    request: Request,
    username: str,
    score_threshold: Optional[str] = Form(None),
    min_articles_kept: Optional[str] = Form(None),
    reset_score_threshold: Optional[str] = Form(None),
    reset_min_articles_kept: Optional[str] = Form(None),
    _=Depends(verify),
):
    def _to_int(v: Optional[str]) -> Optional[int]:
        if v is None or v.strip() == "":
            return None
        try:
            return int(v.strip())
        except ValueError:
            return None

    profile = load_user(username)
    st = _to_int(score_threshold)
    ma = _to_int(min_articles_kept)
    if reset_score_threshold == "1":
        profile.pop("score_threshold", None)
    elif st is not None:
        profile["score_threshold"] = max(1, min(10, st))
    if reset_min_articles_kept == "1":
        profile.pop("min_articles_kept", None)
    elif ma is not None:
        profile["min_articles_kept"] = max(1, min(10, ma))
    save_user(username, profile)
    return RedirectResponse(
        f"/settings?toast={quote(t(request, 'Thresholds of {name} updated.', name=username))}&toast_type=success#thresholds",
        status_code=303
    )


def _after_save(request: Request, next_url: str, anchor: str, msg: str, kind: str = "success"):
    if next_url.startswith("/setup/"):
        return RedirectResponse(f"{next_url}?toast={quote(msg)}&toast_type={kind}", status_code=303)
    return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type={kind}#{anchor}", status_code=303)


def _back_with_error(request: Request, next_url: str, anchor: str, msg: str, stay: str):
    target = stay if next_url.startswith("/setup/") else ""
    return _after_save(request, target or next_url, anchor, msg, "danger")


@router.post("/settings/general")
def save_settings_general(
    request: Request,
    ui_language: str = Form("en"),
    default_language: str = Form("en"),
    timezone: str = Form("Europe/Paris"),
    update_check_field: str = Form(""),
    update_check: Optional[str] = Form(None),
    next: str = Form(""),
    _=Depends(verify),
):
    import zoneinfo
    timezone = timezone.strip()
    if timezone not in zoneinfo.available_timezones():
        return _back_with_error(request, next, "general", t(request, "Unknown time zone: {tz}", tz=timezone), "/setup/1")
    values = {
        "UI_LANGUAGE": ui_language if ui_language in i18n.SUPPORTED else "en",
        "DEFAULT_LANGUAGE": default_language if default_language in config.LANGUAGES else "en",
        "MOSAIC_TIMEZONE": timezone,
    }
    # The check box is only read from a form that has it (an unticked box sends nothing)
    if update_check_field:
        values["UPDATE_CHECK"] = "true" if update_check == "on" else "false"
    settings_store.set_values(values)
    resp = _after_save(request, next, "general", t(request, "Settings saved."))
    # The browser follows the language just chosen (the EN/FR selector can still switch it)
    if ui_language in i18n.SUPPORTED:
        resp.set_cookie(i18n.COOKIE, ui_language, max_age=365 * 86400, samesite="lax")
    return resp


@router.post("/settings/security")
def save_settings_security(
    request: Request,
    username: str = Form(...),
    password: str = Form(""),
    password2: str = Form(""),
    next: str = Form(""),
    _=Depends(verify),
):
    username = username.strip()
    if not re.fullmatch(r"[A-Za-z0-9._@-]{1,40}", username):
        return _back_with_error(request, next, "security", t(request, "User name: letters, digits and . _ @ - only."), "")
    if password or password2:
        error = password_error(request, password, password2)
        if error:
            return _back_with_error(request, next, "security", error, "")
    if password:
        settings_store.set_admin(username, password)
    else:
        settings_store.set_values({"UI_USERNAME": username})
    resp = _after_save(request, next, "security", t(request, "Account saved."))
    # The sessions of the old credentials are over: this browser gets a new one
    session = getattr(request.state, "session", None)
    if session:
        sessions.set_cookie(request, resp, sessions.create(session["remember"], alone=True), session["remember"])
    return resp


@router.post("/settings/ai-engine")
def save_settings_ai_engine(
    request: Request,
    provider: str = Form(""),
    model_scoring: str = Form(""),
    model_summaries: str = Form(""),
    ollama_url_value: str = Form("", alias="ollama_url"),
    openai_base_url: str = Form(""),
    openai_api_key: str = Form(""),
    clear_openai_api_key: str = Form(""),
    openrouter_api_key: str = Form(""),
    clear_openrouter_api_key: str = Form(""),
    num_thread: int = Form(0),
    num_ctx_scoring: Optional[int] = Form(None),   # Advanced settings; kept when absent (wizard)
    num_ctx_summaries: Optional[int] = Form(None),
    fast_scoring: str = Form(""),
    fast_summaries: str = Form(""),
    fast_mode: str = Form(""),   # both passes at once (for scripts)
    fast_fields: str = Form(""), # the form carries the fast mode switches
    next: str = Form(""),
    _=Depends(verify),
):
    for url in (ollama_url_value, openai_base_url):
        if url.strip() and not re.match(r"https?://", url.strip()):
            return _back_with_error(request, next, "engine", t(request, "An address must start with http:// or https://"), "/setup/2")
    updates = {
        "OLLAMA_URL": ollama_url_value.strip().rstrip("/") or None,
        "OPENAI_BASE_URL": openai_base_url.strip().rstrip("/"),
        "OLLAMA_NUM_THREAD": str(max(0, min(256, num_thread))),
    }
    if num_ctx_scoring is not None:
        updates["OLLAMA_NUM_CTX_SCORING"] = str(max(0, min(262144, num_ctx_scoring)))
    if num_ctx_summaries is not None:
        updates["OLLAMA_NUM_CTX_SUMMARIES"] = str(max(0, min(262144, num_ctx_summaries)))
    if fast_fields or fast_mode:
        updates.update(fast_mode_updates(bool(fast_scoring or fast_mode), bool(fast_summaries or fast_mode)))
    for key, value, clear in (("OPENAI_API_KEY", openai_api_key, clear_openai_api_key),
                              ("OPENROUTER_API_KEY", openrouter_api_key, clear_openrouter_api_key)):
        if clear:
            updates[key] = ""
        elif value.strip():
            updates[key] = value.strip()
    if next.startswith("/setup/") and not provider:
        return _back_with_error(request, next, "engine", t(request, "Choose where the AI runs."), "/setup/2")
    if provider:
        if provider not in LLM_PROVIDERS or not model_scoring.strip() or not model_summaries.strip():
            return _back_with_error(request, next, "engine", t(request, "Choose a provider and both models."), "/setup/2")
        updates.update({"DEFAULT_SCORING_PROVIDER": provider, "OLLAMA_MODEL_SCORING": model_scoring.strip(),
                        "DEFAULT_SUMMARIES_PROVIDER": provider, "OLLAMA_MODEL_SUMMARIES": model_summaries.strip()})
    try:
        settings_store.set_values(updates)
    except ValueError:
        return _back_with_error(request, next, "engine", t(request, "Invalid value."), "/setup/2")
    return _after_save(request, next, "engine", t(request, "AI engine saved."))


@router.post("/settings/mail")
def save_settings_mail(
    request: Request,
    smtp_host: str = Form(""),
    smtp_port: str = Form("587"),
    smtp_security: str = Form("starttls"),
    smtp_user: str = Form(""),
    smtp_password: str = Form(""),
    clear_smtp_password: str = Form(""),
    mail_from: str = Form(""),
    mail_from_name: str = Form(""),
    admin_email: str = Form(""),
    admin_email_field: str = Form(""),   # sent by the form: an empty admin_email then empties ADMIN_EMAIL
    run_report_field: str = Form(""),    # the report block is in the form (Settings only, not the wizard)
    run_report: str = Form(""),
    run_report_days: list[str] = Form([]),
    run_report_time: str = Form(""),
    ui_url: str = Form(""),
    next: str = Form(""),
    _=Depends(verify),
):
    if smtp_port.strip() and not smtp_port.strip().isdigit():
        return _back_with_error(request, next, "mail", t(request, "Invalid port."), "/setup/3")
    # Administrator address (issue #28): alerts only, never the subscribers. Left as is when the form has no such field.
    with_admin = bool(admin_email_field or admin_email.strip())
    if admin_email.strip() and not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", admin_email.strip()):
        return _back_with_error(request, next, "mail", t(request, "Invalid administrator address."), "/setup/3")
    updates = {
        "SMTP_HOST": smtp_host.strip(),
        "SMTP_PORT": smtp_port.strip() or "587",
        "SMTP_SECURITY": smtp_security if smtp_security in ("starttls", "ssl", "none") else "starttls",
        "SMTP_USER": smtp_user.strip(),
        "MAIL_FROM": mail_from.strip(),
        "MAIL_FROM_NAME": mail_from_name.strip(),
    }
    if with_admin:
        updates["ADMIN_EMAIL"] = admin_email.strip()
    # Report of the newsletters for the administrator (issue #29)
    if run_report_field:
        days = [d for d in settings_forms.REPORT_DAYS if d in run_report_days]
        on = run_report in ("true", "on", "1")
        if not re.fullmatch(r"([01]?\d|2[0-3]):[0-5]\d", run_report_time.strip() or "07:30"):
            return _back_with_error(request, next, "mail", t(request, "Invalid report time."), "/setup/3")
        if on and not days:
            return _back_with_error(request, next, "mail", t(request, "Choose at least one day for the report."), "/setup/3")
        if on and not (admin_email.strip() if with_admin else settings_store.get("ADMIN_EMAIL")):
            return _back_with_error(request, next, "mail", t(request, "The report goes to the administrator address: fill it in first."), "/setup/3")
        if ui_url.strip() and not re.fullmatch(r"https?://[^\s/]+(/[^\s]*)?", ui_url.strip()):
            return _back_with_error(request, next, "mail", t(request, "Invalid address of the interface."), "/setup/3")
        updates["RUN_REPORT"] = "true" if on else "false"
        updates["RUN_REPORT_DAYS"] = "" if len(days) in (0, 7) else ",".join(days)
        updates["RUN_REPORT_TIME"] = run_report_time.strip() or "07:30"
        updates["UI_URL"] = ui_url.strip()
    if clear_smtp_password:
        updates["SMTP_PASSWORD"] = ""
    elif smtp_password:
        updates["SMTP_PASSWORD"] = smtp_password
    try:
        settings_store.set_values(updates)
    except ValueError:
        return _back_with_error(request, next, "mail", t(request, "Invalid value."), "/setup/3")
    return _after_save(request, next, "mail", t(request, "E-mail settings saved."))


@router.post("/settings/test-mail")
def settings_test_mail(
    request: Request,
    to: str = Form(""),
    smtp_host: str = Form(None),
    smtp_port: str = Form(None),
    smtp_security: str = Form(None),
    smtp_user: str = Form(None),
    smtp_password: str = Form(""),
    clear_smtp_password: str = Form(""),
    mail_from: str = Form(None),
    mail_from_name: str = Form(None),
    _=Depends(verify),
):
    """Sends one short e-mail with the values typed in the form (saved ones for the fields not sent,
    and for an empty password field), with the same transport as lib/Mosaic.Mail.ps1."""
    import smtplib
    import ssl
    from email.message import EmailMessage
    from email.utils import formataddr
    from fastapi.responses import JSONResponse
    saved = settings_store.get
    typed = {"SMTP_HOST": smtp_host, "SMTP_PORT": smtp_port, "SMTP_SECURITY": smtp_security, "SMTP_USER": smtp_user,
             "MAIL_FROM": mail_from, "MAIL_FROM_NAME": mail_from_name}

    def get(key, default=""):
        if key == "SMTP_PASSWORD":
            return "" if clear_smtp_password else (smtp_password or saved(key, default))
        value = typed.get(key)
        return value.strip() if value is not None and value.strip() else (default if value is not None else saved(key, default))

    to = to.strip()
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", to):
        return JSONResponse({"ok": False, "message": t(request, "Enter a valid recipient address.")})
    host = get("SMTP_HOST")
    if not host:
        return JSONResponse({"ok": False, "message": t(request, "Enter the SMTP server (msmtp sends from the generator and cannot be tested here).")})
    if not get("SMTP_PORT", "587").isdigit():
        return JSONResponse({"ok": False, "message": t(request, "Invalid port.")})
    msg = EmailMessage()
    msg["Subject"] = t(request, "Mosaic — test e-mail")
    msg["From"] = formataddr((get("MAIL_FROM_NAME", "Mosaic"), get("MAIL_FROM", "mosaic@localhost")))
    msg["To"] = to
    msg.set_content(t(request, "This e-mail confirms that Mosaic can send newsletters with these settings."))
    port, security = int(get("SMTP_PORT", "587") or 587), get("SMTP_SECURITY", "starttls")
    try:
        if security == "ssl":
            server = smtplib.SMTP_SSL(host, port, timeout=20, context=ssl.create_default_context())
        else:
            server = smtplib.SMTP(host, port, timeout=20)
        with server:
            if security == "starttls":
                server.starttls(context=ssl.create_default_context())
            if get("SMTP_USER"):
                server.login(get("SMTP_USER"), get("SMTP_PASSWORD"))
            server.send_message(msg)
        return JSONResponse({"ok": True, "message": t(request, "Sent to {to}: check the inbox (and the spam folder).", to=to)})
    except smtplib.SMTPAuthenticationError:
        return JSONResponse({"ok": False, "message": t(request, "The server refused the user name or the password.")})
    except (smtplib.SMTPException, OSError, ssl.SSLError) as e:
        return JSONResponse({"ok": False, "message": t(request, "Sending failed: {detail}", detail=str(e)[:200])})
