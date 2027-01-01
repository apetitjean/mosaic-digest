"""First run: account creation (/welcome) and the setup wizard (/setup/1..6)."""
import re
from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import HTMLResponse, RedirectResponse
import config
import git_utils
import i18n
import sessions
import settings_store
from i18n import t
from web import templates, verify
from core import save_feeds
from settings_forms import _example_feeds, current_settings, password_error

router = APIRouter()


SETUP_STEPS = 6


def _setup_summary(request: Request, s: dict) -> list:
    lang_label = i18n.SUPPORTED.get(s["ui_language"], s["ui_language"])
    model_info = f'{s["provider"]} — {s["model_scoring"]} / {s["model_summaries"]}'
    if s["provider"] == "ollama":
        model_info += f' — {s["ollama_url"]}'
        if s["num_thread"]:
            model_info += " — " + t(request, "{n} threads", n=s["num_thread"])
    return [
        (True, t(request, "Language and region"),
         f'{lang_label} · {config.LANGUAGES.get(s["default_language"], s["default_language"])} · {s["timezone"]}', "/setup/1"),
        (True, t(request, "Administrator account"), s["username"], "/settings#security"),
        (bool(s["model_scoring"] and s["model_summaries"]), t(request, "AI engine"), model_info, "/setup/2"),
        (s["mail_ready"], t(request, "E-mails"),
         (f'{s["smtp_host"] or "msmtp"} — {s["mail_from"]}') if s["mail_ready"] else t(request, "Not set: newsletters are only archived"), "/setup/3"),
        (s["feeds_count"] > 0, t(request, "Feeds"), t(request, "{c} categories, {f} feeds", c=s["feeds_cat_count"], f=s["feeds_count"]), "/setup/4"),
        (bool(s["subscribers"]), t(request, "Subscribers"), ", ".join(s["subscribers"]) or t(request, "None yet"), "/setup/5"),
    ]


def _welcome(request: Request, **extra):
    return templates.TemplateResponse(request, "welcome.html", {
        "request": request, "setup_mode": True, "version": config.APP_VERSION,
        "open": settings_store.welcome_open(), "minutes": settings_store.welcome_window_minutes(),
        "username": settings_store.username(), **extra})


@router.get("/welcome", response_class=HTMLResponse)
def welcome_page(request: Request):
    """First run, no account: the first visitor creates it (no sign-in), within the window after the start."""
    if settings_store.password_mode() != "none":
        return RedirectResponse("/", status_code=303)
    return _welcome(request)


@router.post("/welcome", response_class=HTMLResponse)
def welcome_create(request: Request, username: str = Form(""), password: str = Form(""), password2: str = Form("")):
    if settings_store.password_mode() != "none":
        return RedirectResponse("/", status_code=303)
    if not settings_store.welcome_open():
        return _welcome(request)
    username = username.strip()
    error = (t(request, "User name: letters, digits and . _ @ - only.") if not re.fullmatch(r"[A-Za-z0-9._@-]{1,40}", username)
             else password_error(request, password, password2))
    if error:
        return _welcome(request, error=error, username=username)
    settings_store.set_admin(username, password)
    resp = _welcome(request, created=username)
    sessions.set_cookie(request, resp, sessions.create(False), False)   # the wizard follows without typing them again
    return resp


@router.get("/setup", response_class=HTMLResponse)
def setup_start(_=Depends(verify)):
    return RedirectResponse("/setup/1", status_code=303)


@router.get("/setup/{step}", response_class=HTMLResponse)
def setup_page(request: Request, step: int, _=Depends(verify)):
    if step < 1 or step > SETUP_STEPS:
        return RedirectResponse("/setup/1", status_code=303)
    s = current_settings(request)
    if step == SETUP_STEPS:
        s["summary"] = _setup_summary(request, s)
    return templates.TemplateResponse(request, "setup.html", {
        "request": request, "step": step, "s": s, "setup_mode": True, "version": config.APP_VERSION,
    })


@router.post("/setup/feeds")
def setup_feeds(request: Request, mode: str = Form("example"), categories: list[str] = Form(default=[]), _=Depends(verify)):
    if mode == "example":
        example = _example_feeds()
        keep = set(categories)
        save_feeds({**example, "categories": [c for c in example.get("categories", []) if c["name"] in keep]})
    elif mode == "empty":
        save_feeds({"categories": []})
    git_utils.commit("feat(feeds): feeds chosen in the setup wizard", ["feeds.json"])
    return RedirectResponse("/setup/5", status_code=303)


@router.post("/setup/finish")
def setup_finish(_=Depends(verify)):
    settings_store.set_values({"SETUP_COMPLETED": "true"})
    return RedirectResponse("/", status_code=303)
