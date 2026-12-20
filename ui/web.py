"""Templates and sign-in shared by every page of the interface: HTTP Basic check (`verify`), first-run wizard redirect."""
from typing import Optional
from fastapi import Depends, HTTPException, Request
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from fastapi.templating import Jinja2Templates
import git_utils
import i18n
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


def verify(request: Request, credentials: Optional[HTTPBasicCredentials] = Depends(security)):
    if settings_store.password_mode() == "none":
        # No account yet: the first page creates it
        if request.method == "GET":
            raise HTTPException(status_code=303, headers={"Location": "/welcome"})
        raise HTTPException(status_code=403, detail="Create the administrator account first (/welcome)")
    if credentials is None or not settings_store.check_credentials(credentials.username, credentials.password):
        raise HTTPException(status_code=401, headers={"WWW-Authenticate": "Basic"})
    if request.method == "GET" and not request.url.path.startswith(SETUP_OPEN_PATHS) and settings_store.setup_pending():
        raise HTTPException(status_code=303, headers={"Location": "/setup"})
    return credentials.username
