"""Templates and sign-in shared by every page of the interface: session or HTTP Basic check (`verify`), first-run wizard redirect."""
from typing import Optional
from urllib.parse import quote, urlparse
from fastapi import Depends, HTTPException, Request
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from fastapi.templating import Jinja2Templates
import git_utils
import i18n
import sessions
import settings_store
import update_check

templates = Jinja2Templates(directory="templates")


# Newer Mosaic release, for the footer badge and the dashboard banner (issue #9); reads a cache, never waits
templates.env.globals["update_info"] = update_check.status


templates.env.globals["git_error"] = git_utils.last_error


i18n.install(templates)


security = HTTPBasic(auto_error=False)


# Pages reachable while the first-run wizard is pending (everything else redirects to it)
SETUP_OPEN_PATHS = ("/setup", "/welcome", "/lang/", "/feeds/import-youtube", "/api/", "/settings/test-", "/settings/ollama-pull")


def safe_next(target: str) -> str:
    """Page to open after the sign-in: a path of this site, else the dashboard."""
    if (not target.startswith("/") or target.startswith("//") or "\\" in target or not target.isprintable()
            or target.split("?")[0] in ("/login", "/logout")):
        return "/"
    return target


def _sign_in_needed(request: Request) -> HTTPException:
    """A page opened in a browser goes to /login; scripts get 401, with a Basic challenge."""
    if "text/html" in request.headers.get("accept", ""):
        if request.method in ("GET", "HEAD"):
            back, unsaved = request.url.path + (f"?{request.url.query}" if request.url.query else ""), ""
        else:
            # A form sent after the end of the session: back to its page, which says that nothing was saved
            back, unsaved = urlparse(request.headers.get("referer", "")).path or "/", "unsaved=1"
        back = safe_next(back)
        query = "&".join(q for q in (f"next={quote(back, safe='')}" if back != "/" else "", unsaved) if q)
        return HTTPException(status_code=303, headers={"Location": "/login" + (f"?{query}" if query else "")})
    # The script of a page (it has a Referer): no challenge, or the browser would open its own password window
    return HTTPException(status_code=401, headers={} if request.headers.get("referer") else {"WWW-Authenticate": "Basic"})


def verify(request: Request, credentials: Optional[HTTPBasicCredentials] = Depends(security)):
    if settings_store.password_mode() == "none":
        # No account yet: the first page creates it
        if request.method == "GET":
            raise HTTPException(status_code=303, headers={"Location": "/welcome"})
        raise HTTPException(status_code=403, detail="Create the administrator account first (/welcome)")
    session = sessions.check(request.cookies.get(sessions.COOKIE))
    if session:
        request.state.session = session   # the cookie is sent again when renewed (main.renew_session_cookie)
    elif credentials is None or not settings_store.check_credentials(credentials.username, credentials.password):
        raise _sign_in_needed(request)
    if request.method == "GET" and not request.url.path.startswith(SETUP_OPEN_PATHS) and settings_store.setup_pending():
        raise HTTPException(status_code=303, headers={"Location": "/setup"})
    return settings_store.username()
