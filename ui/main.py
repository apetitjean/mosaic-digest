import asyncio
from contextlib import asynccontextmanager
from html import escape as html_escape
from pathlib import Path
from urllib.parse import urlparse
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse, PlainTextResponse
from fastapi.staticfiles import StaticFiles
import config
import config_check
import sessions
import storage
import settings_store
import update_check
from i18n import t
from routers import dashboard, feeds, login, logs, settings, setup, stats, users

def announce_first_run():
    """No account yet: say in the log how to create it (browser within the window, or set it in advance)."""
    if settings_store.password_mode() == "none":
        minutes = settings_store.welcome_window_minutes()
        bar = "=" * 72
        print(f"\n{bar}\n Mosaic — first run: no administrator account yet.\n"
              f" Open the web interface: its first page creates the account"
              + (f" (within {minutes} minutes of this start;\n after that, restart the container to open it again)" if minutes else "")
              + ".\n Unattended install: set UI_USERNAME and UI_PASSWORD_HASH (python manage.py hash-password)\n"
              f" or UI_PASSWORD_FILE in the environment.\n{bar}\n", flush=True)


@asynccontextmanager
async def lifespan(_app):
    announce_first_run()
    config_check.log_startup()      # summary and problems in the log (issue #21)
    update_check.refresh_if_due()   # new release check, in the background (issue #9)
    yield


app = FastAPI(title="Mosaic", version=config.APP_VERSION, lifespan=lifespan)


@app.exception_handler(storage.DamagedFileError)
async def damaged_file(request: Request, exc: storage.DamagedFileError):
    """A damaged JSON file is reported, never written over (issue #15)."""
    try:
        shown = exc.path.relative_to(config.DATA_DIR)
    except ValueError:
        shown = exc.path.name
    msg = t(request, "The file {file} is damaged ({reason}). Mosaic left it as it is and changes nothing until it is fixed by hand or restored from a backup.", file=str(shown), reason=exc.reason)
    if request.url.path.startswith("/api/") or "application/json" in request.headers.get("accept", ""):
        return JSONResponse({"detail": msg}, status_code=500)
    body = f'<!DOCTYPE html><html><head><meta charset="utf-8"><title>Mosaic</title></head><body style="font-family:sans-serif;max-width:720px;margin:3em auto"><h1>⚠️ Mosaic</h1><p>{html_escape(msg)}</p><p><a href="/">← {html_escape(t(request, "Dashboard"))}</a></p></body></html>'
    return HTMLResponse(body, status_code=500)


# Writes of the interface are made one at a time: two pages saving at once (two tabs, two clicks) would each
# read a file, change it and write it back, the second one erasing the first (issue #15). Checks that only
# call a server (connection tests, feed checks, model installs) are left out, so a slow server never blocks
# saving. The worker writes other files (seen articles, delivery status, digest cache), or waits (clear-today).
_WRITE_LOCK = asyncio.Lock()


_UNLOCKED_POSTS = ("/feeds/youtube-info", "/feeds/test", "/feeds/detect", "/feeds/catalog/check", "/feeds/import-youtube",
                   "/settings/test-llm", "/settings/test-server", "/settings/test-mail",
                   "/settings/ollama-pull", "/feedback")


@app.middleware("http")
async def one_write_at_a_time(request: Request, call_next):
    if request.method in ("GET", "HEAD", "OPTIONS") or request.url.path in _UNLOCKED_POSTS:
        return await call_next(request)
    async with _WRITE_LOCK:
        return await call_next(request)


@app.middleware("http")
async def same_origin_writes(request: Request, call_next):
    """Cross-site request forgery guard. The browser re-sends the HTTP Basic credentials by itself, so a page
    of another site could post a form here: a write (POST…) whose Origin (or Referer) names another host is
    refused (SameSite already keeps the session cookie out of such a form). Requests without either header (scripts, curl) are not browser forms and go through."""
    if request.method not in ("GET", "HEAD", "OPTIONS"):
        source = request.headers.get("origin") or request.headers.get("referer")
        if source:
            allowed = {h.strip().lower() for h in (request.headers.get("host", ""),
                                                   *request.headers.get("x-forwarded-host", "").split(",")) if h.strip()}
            if (urlparse(source).netloc or "").lower() not in allowed:
                return PlainTextResponse("Cross-site request refused", status_code=403)
    return await call_next(request)


@app.middleware("http")
async def renew_session_cookie(request: Request, call_next):
    """The cookie of "Stay signed in" has a date: sent again when a visit has started the days again, unless the
    page has just set or removed it."""
    response = await call_next(request)
    session = getattr(request.state, "session", None)
    if (session and session["renewed"] and session["remember"]
            and not any(c.startswith(f"{sessions.COOKIE}=") for c in response.headers.getlist("set-cookie"))):
        sessions.set_cookie(request, response, request.cookies[sessions.COOKIE], True)
    return response


# Bootstrap, shipped with Mosaic (issue #61); no sign-in: the first-run page needs it, and the files are public
app.mount("/static", StaticFiles(directory=Path(__file__).with_name("static")), name="static")

for _router in (login, dashboard, feeds, users, settings, setup, logs, stats):
    app.include_router(_router.router)
