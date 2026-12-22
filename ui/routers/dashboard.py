"""Dashboard, interface language, feedback, update banner, status API."""
import json
from typing import Optional
from urllib.parse import urlparse, quote
from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import HTMLResponse, RedirectResponse
import config
import feedback
import i18n
import update_check
from i18n import t
from web import templates, verify
from core import _config_problems, category_names, list_users, load_feeds, ollama_url, scoring_problems, unknown_categories
from llm_admin import load_env_models

router = APIRouter()


@router.get("/lang/{code}")
def set_ui_language(code: str, request: Request):
    """Switches the interface language (cookie) and goes back to the page.
    No sign-in: it only sets a cookie, and the first-run page (no account yet) needs it.
    The way back keeps only the path of the referer, so it never leaves this site."""
    back = request.headers.get("referer") or "/"
    parsed = urlparse(back)
    target = (parsed.path or "/") + (f"?{parsed.query}" if parsed.query else "")
    resp = RedirectResponse(target, status_code=303)
    if code in i18n.SUPPORTED:
        resp.set_cookie(i18n.COOKIE, code, max_age=365 * 24 * 3600, samesite="lax")
    return resp


@router.get("/", response_class=HTMLResponse)
def dashboard(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    users = list_users()
    known = category_names(feeds_data)
    for u in users:
        u["_unknown_cats"] = unknown_categories(u, known)
    cat_count = len(feeds_data.get("categories", []))
    feed_count = sum(len(c.get("feeds", [])) for c in feeds_data.get("categories", []))
    return templates.TemplateResponse(request, "dashboard.html", {
        "request": request,
        "users": users,
        "cat_count": cat_count,
        "feed_count": feed_count,
        "version": config.APP_VERSION,
        "languages": config.LANGUAGES,
        "feedback_invite": feedback.invitation(),
        "config_check": _config_problems(request),
        "scoring_problems": scoring_problems(),
    })


# ── Feedback (issue #13): a pre-filled GitHub issue, Mosaic sends nothing itself ──
@router.get("/feedback", response_class=HTMLResponse)
def feedback_page(request: Request, kind: str = "feedback", _=Depends(verify)):
    return templates.TemplateResponse(request, "feedback.html", {
        "request": request,
        "kind": kind if kind in feedback.KINDS else "feedback",
        "details": feedback.details(load_env_models(), ollama_url()),
        "version": config.APP_VERSION,
    })


@router.post("/feedback")
def send_feedback(
    request: Request,
    kind: str = Form("feedback"),
    works: str = Form(""),
    not_working: str = Form(""),
    idea: str = Form(""),
    include_details: Optional[str] = Form(None),
    _=Depends(verify),
):
    lines = feedback.details(load_env_models(), ollama_url()) if include_details == "on" else []
    url = feedback.issue_url(kind, works, not_working, idea, lines)
    if not url:
        msg = t(request, "Write at least one of the fields.")
        return RedirectResponse(f"/feedback?kind={quote(kind)}&toast={quote(msg)}&toast_type=warning", status_code=303)
    feedback.close_invitation()
    return RedirectResponse(url, status_code=303)


@router.post("/feedback/dismiss")
def dismiss_feedback_invitation(_=Depends(verify)):
    feedback.close_invitation()
    return RedirectResponse("/", status_code=303)


@router.get("/api/status")
def api_status(_=Depends(verify)):
    default = {"queue": [], "running": None, "running_since": None}
    queue_file = config.DATA_DIR / "queue.json"
    if not queue_file.exists():
        return default
    try:
        return json.loads(queue_file.read_text())
    except Exception:
        return default


@router.post("/update/dismiss")
def dismiss_update(version: str = Form(""), _=Depends(verify)):
    """Hides the new release banner of the dashboard until the next release (issue #9)."""
    update_check.dismiss(version)
    return RedirectResponse("/", status_code=303)
