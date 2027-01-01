"""Sign-in page (/login), with its "Stay signed in" box, and sign-out."""
from typing import Optional
from fastapi import APIRouter, Form, Request
from fastapi.responses import HTMLResponse, RedirectResponse
import sessions
import settings_store
from i18n import t
from web import safe_next, templates

router = APIRouter()


def _page(request: Request, status: int = 200, **values):
    resp = templates.TemplateResponse(request, "login.html", {
        "request": request, "setup_mode": True, "signed_out": True, "days": sessions.REMEMBER_DAYS, **values}, status_code=status)
    resp.headers["Cache-Control"] = "no-store"
    return resp


@router.get("/login", response_class=HTMLResponse)
def login_page(request: Request, next: str = "", unsaved: str = ""):
    if settings_store.password_mode() == "none":
        return RedirectResponse("/welcome", status_code=303)
    if sessions.check(request.cookies.get(sessions.COOKIE)):
        return RedirectResponse(safe_next(next), status_code=303)
    return _page(request, next=safe_next(next), unsaved=bool(unsaved))


@router.post("/login", response_class=HTMLResponse)
def login(request: Request, username: str = Form(""), password: str = Form(""), remember: Optional[str] = Form(None), next: str = Form("")):
    if settings_store.password_mode() == "none":
        return RedirectResponse("/welcome", status_code=303)
    if not settings_store.check_credentials(username.strip(), password):
        return _page(request, 401, next=safe_next(next), username=username, remember=remember == "on",
                     error=t(request, "Wrong user name or password."))
    sessions.end(request.cookies.get(sessions.COOKIE))
    resp = RedirectResponse(safe_next(next), status_code=303)
    sessions.set_cookie(request, resp, sessions.create(remember == "on"), remember == "on")
    return resp


@router.post("/logout")
def logout(request: Request):
    """No sign-in check: it only ends the session of the cookie it receives."""
    sessions.end(request.cookies.get(sessions.COOKIE))
    resp = RedirectResponse("/login", status_code=303)
    resp.delete_cookie(sessions.COOKIE)
    return resp
