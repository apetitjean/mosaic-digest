import asyncio
import csv
import datetime
import io
import json
import os
import re
import zipfile
import shutil
import threading
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Optional
from xml.etree import ElementTree as ET

import feedparser
import httpx
from html import escape as html_escape
from html.parser import HTMLParser
from urllib.parse import urljoin, urlparse, quote
from fastapi import Depends, FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse, RedirectResponse, Response
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from fastapi.templating import Jinja2Templates

import config
import config_check
import cron_utils
import git_utils
import storage
import feedback
import i18n
import settings_store
import update_check
from i18n import t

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
_UNLOCKED_POSTS = ("/feeds/youtube-info", "/feeds/test", "/feeds/detect", "/feeds/import-youtube",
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
    refused. Requests without either header (scripts, curl) are not browser forms and go through."""
    if request.method not in ("GET", "HEAD", "OPTIONS"):
        source = request.headers.get("origin") or request.headers.get("referer")
        if source:
            allowed = {h.strip().lower() for h in (request.headers.get("host", ""),
                                                   *request.headers.get("x-forwarded-host", "").split(",")) if h.strip()}
            if (urlparse(source).netloc or "").lower() not in allowed:
                return PlainTextResponse("Cross-site request refused", status_code=403)
    return await call_next(request)


LOG_FILE = Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log"))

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


def ollama_url() -> str:
    """Ollama address seen from the UI: OLLAMA_URL of .env (same value as the generator)."""
    return settings_store.get("OLLAMA_URL", "http://host.docker.internal:11434").rstrip("/")


# ── Helpers ───────────────────────────────────────────────────────────────────

def load_feeds() -> dict:
    # First run: feeds.json (not versioned) is created from the feeds.example.json template
    example = config.DATA_DIR / "feeds.example.json"
    if not config.FEEDS_FILE.exists() and example.exists():
        storage.write_text_atomic(config.FEEDS_FILE, example.read_text(encoding="utf-8"))
    return storage.read_json(config.FEEDS_FILE)


def save_feeds(data: dict):
    storage.write_json_atomic(config.FEEDS_FILE, data)


# A subscriber folder name, as it may appear in a URL or a form: no ".", "/", "\" or other
# character that could leave users/ (user_dirname() only produces a-z 0-9 _ -).
USER_DIR_RE = re.compile(r"[A-Za-z0-9_-]{1,64}")


def _confined(path: Path, root: Path) -> bool:
    """True when path, symbolic links resolved, is a direct child of root (resolved too)."""
    try:
        return path.resolve(strict=False).parent == root.resolve(strict=True)
    except OSError:
        return False


def _is_user_dir(d: Path) -> bool:
    """A real subscriber folder: valid name, a directory (not a symbolic link) holding profile.json,
    inside users/."""
    return (USER_DIR_RE.fullmatch(d.name) is not None and d.is_dir() and not d.is_symlink()
            and (d / "profile.json").is_file() and _confined(d, config.USERS_DIR))


def _resolve_user_dir(username: str) -> str:
    """Real folder name of an existing subscriber (name matched ignoring case).
    Anything else (unknown name, "..", a path, a symbolic link) gets a 404 before any file is touched:
    every route builds its paths from the value returned here."""
    if USER_DIR_RE.fullmatch(username or "") and config.USERS_DIR.is_dir():
        for d in config.USERS_DIR.iterdir():
            if d.name.lower() == username.lower() and _is_user_dir(d):
                return d.name
    raise HTTPException(status_code=404, detail="Subscriber not found")


def user_dirname(name: str) -> str:
    """Folder name of a subscriber (users/<folder>, archives/<folder>): lower case, accents removed,
    spaces as "_", only a-z 0-9 _ -."""
    import unicodedata
    ascii_name = unicodedata.normalize("NFKD", name).encode("ascii", "ignore").decode()
    return re.sub(r"[^a-z0-9_-]", "", ascii_name.strip().lower().replace(" ", "_"))


def user_job_pending(dirname: str) -> bool:
    """True when a generation of this subscriber is triggered, queued or running (queue.json)."""
    if (config.DATA_DIR / f"generate-{dirname}").exists():
        return True
    try:
        q = json.loads((config.DATA_DIR / "queue.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    jobs = list(q.get("queue") or []) + ([q["running"]] if q.get("running") else [])
    return any((j.get("user") if isinstance(j, dict) else j) == dirname for j in jobs)


def _normalize_frequency(value) -> str:
    """'weekly' (ignoring case and spaces), or 'daily' for any other value.
    Same rule as tools/Invoke-MosaicScheduler.ps1: the form and the scheduler see the same frequency."""
    return "weekly" if str(value or "").strip().lower() == "weekly" else "daily"


def _clamp_a_retenir(value) -> int:
    """Number of highlights: bounded integer; config.A_RETENIR_DEFAULT when missing or invalid."""
    try:
        n = int(value)
    except (TypeError, ValueError):
        return config.A_RETENIR_DEFAULT
    return max(config.A_RETENIR_MIN, min(config.A_RETENIR_MAX, n))


def load_user(username: str) -> dict:
    dirname = _resolve_user_dir(username)
    profile_file = config.USERS_DIR / dirname / "profile.json"
    if not profile_file.exists():
        raise HTTPException(status_code=404, detail=f"User '{username}' not found")
    p = storage.read_json(profile_file)
    p.setdefault("enabled", True)
    p.setdefault("max_per_cat", 6)
    p["a_retenir_max"] = _clamp_a_retenir(p.get("a_retenir_max"))
    p.setdefault("max_videos_per_cat", 3)
    p.setdefault("language", default_newsletter_language())
    p.setdefault("weather_enabled", False)
    p.setdefault("weather_city", "")
    p.setdefault("weather_country_code", "FR")
    p.setdefault("weather_units", "auto")
    p.setdefault("source_languages", [])
    p.setdefault("include_unknown_language", True)
    p.setdefault("weather_ephemeris", True)
    p.setdefault("weather_nameday", True)
    p.setdefault("weather_tides", False)
    p.setdefault("weather_tides_city", "")
    p.setdefault("categories", None)
    p.setdefault("delivery_time", "")
    p["frequency"] = _normalize_frequency(p.get("frequency"))
    p.setdefault("weekly_day", 5)
    p.setdefault("feed_overrides", {})
    return p


def save_user(username: str, data: dict):
    dirname = _resolve_user_dir(username)
    profile_file = config.USERS_DIR / dirname / "profile.json"
    storage.write_json_atomic(profile_file, data)


def read_env_value(key: str, default: str = "") -> str:
    """One setting of .env (see settings_store)."""
    return settings_store.get(key, default)


def default_newsletter_language() -> str:
    """Newsletter language for profiles without one: DEFAULT_LANGUAGE in .env, else English."""
    return (read_env_value("DEFAULT_LANGUAGE", "en") or "en").lower()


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


def load_env_models() -> dict:
    return {
        "DEFAULT_SCORING_PROVIDER": settings_store.get("DEFAULT_SCORING_PROVIDER", "ollama"),
        "DEFAULT_RESUMES_PROVIDER": settings_store.get("DEFAULT_RESUMES_PROVIDER", "ollama"),
        "OLLAMA_MODEL_SCORING": settings_store.get("OLLAMA_MODEL_SCORING", "gemma4:e4b"),
        "OLLAMA_MODEL_RESUMES": settings_store.get("OLLAMA_MODEL_RESUMES", "gemma4:e2b"),
    }


def save_env_models(scoring_provider: str, scoring_model: str, resumes_provider: str, resumes_model: str):
    settings_store.set_values({
        "DEFAULT_SCORING_PROVIDER": scoring_provider, "OLLAMA_MODEL_SCORING": scoring_model,
        "DEFAULT_RESUMES_PROVIDER": resumes_provider, "OLLAMA_MODEL_RESUMES": resumes_model,
    })


def load_env_thresholds() -> dict:
    return {"DEFAULT_SCORE_THRESHOLD": settings_store.get_int("DEFAULT_SCORE_THRESHOLD", 7),
            "DEFAULT_MIN_ARTICLES_KEPT": settings_store.get_int("DEFAULT_MIN_ARTICLES_KEPT", 3)}


def save_env_thresholds(score_threshold: int, min_articles_kept: int):
    settings_store.set_values({"DEFAULT_SCORE_THRESHOLD": str(score_threshold),
                               "DEFAULT_MIN_ARTICLES_KEPT": str(min_articles_kept)})


LLM_PROVIDERS = ("ollama", "openai", "openrouter")
OPENROUTER_URL = "https://openrouter.ai/api/v1"


def openai_settings() -> tuple:
    """(base URL, API key) of the OpenAI-compatible server, from the generator's .env."""
    base = read_env_value("OPENAI_BASE_URL", "").rstrip("/") or "https://api.openai.com/v1"
    return base, read_env_value("OPENAI_API_KEY", "")


def get_openai_models() -> list:
    """Model ids offered by the OpenAI-compatible server (GET /models); empty when unreachable."""
    if not read_env_value("OPENAI_BASE_URL", ""):
        return []
    base, key = openai_settings()
    try:
        headers = {"Authorization": f"Bearer {key}"} if key else {}
        r = httpx.get(f"{base}/models", headers=headers, timeout=3)
        r.raise_for_status()
        return sorted({m.get("id", "") for m in r.json().get("data", []) if m.get("id")})
    except Exception:
        return []


def _error_detail(resp) -> str:
    """Short error text of an LLM API answer (JSON error message when there is one)."""
    try:
        data = resp.json()
        err = data.get("error")
        if isinstance(err, dict):
            err = err.get("message")
        if err:
            return f"HTTP {resp.status_code}: {str(err)[:200]}"
    except Exception:
        pass
    return f"HTTP {resp.status_code}: {resp.text[:200]}"


def server_target(provider: str, url: str = "", key: str = "") -> tuple:
    """(base URL, key) of a provider: the values typed in the form when given, else the saved ones."""
    url, key = (url or "").strip().rstrip("/"), (key or "").strip()
    if provider == "ollama":
        return url or ollama_url(), ""
    if provider == "openrouter":
        return OPENROUTER_URL, key or read_env_value("OPENROUTER_API_KEY", "")
    base, saved_key = openai_settings()
    if url:
        base = url
    elif not read_env_value("OPENAI_BASE_URL", ""):
        base = ""
    return base, key or saved_key


# Models proposed by default (Ollama names); the wizard marks them and offers to install them
MODEL_RECO = {"scoring": "gemma4:e4b", "resumes": "gemma4:e2b"}
INSTALL_SUGGESTIONS = ("gemma4:e4b", "gemma4:e2b")


def _model_reco(name: str) -> list:
    """Passes for which a model is the recommended one: exact name only. Variants (e.g. the QAT
    gemma4:e4b-it-qat) are not marked: measured less reliable without reasoning (fast mode)."""
    return [p for p, r in MODEL_RECO.items() if name == r]


OLLAMA_REGISTRY = os.environ.get("OLLAMA_REGISTRY_URL", "https://registry.ollama.ai").rstrip("/")


def ollama_model_size(model: str):
    """Download size in bytes of an Ollama library model (registry manifest), None when unknown."""
    name, _, tag = model.partition(":")
    if "/" not in name:
        name = f"library/{name}"
    try:
        r = httpx.get(f"{OLLAMA_REGISTRY}/v2/{name}/manifests/{tag or 'latest'}", timeout=5,
                      headers={"Accept": "application/vnd.docker.distribution.manifest.v2+json"})
        r.raise_for_status()
        m = r.json()
        total = sum(int(layer.get("size", 0)) for layer in m.get("layers", [])) + int((m.get("config") or {}).get("size", 0))
        return total or None
    except (httpx.HTTPError, OSError, ValueError, TypeError):
        return None


def list_server_models(provider: str, base: str, key: str) -> list:
    """Models offered by a server: [{"name", "label", "reco"}]. Raises httpx errors when unreachable."""
    headers = {"Authorization": f"Bearer {key}"} if key else {}
    if provider == "ollama":
        r = httpx.get(f"{base}/api/tags", timeout=5)
        r.raise_for_status()
        models = []
        for m in r.json().get("models", []):
            name = m.get("name", "")
            if name.endswith(":latest"):
                name = name[:-7]
            details = m.get("details") or {}
            info = [x for x in (details.get("parameter_size", ""),
                                f'{m.get("size", 0) / 1e9:.1f} GB' if m.get("size") else "") if x]
            models.append({"name": name, "label": name + (f' — {" · ".join(info)}' if info else ""), "reco": _model_reco(name),
                           "size": m.get("size") or 0})
        return sorted(models, key=lambda x: x["name"])
    r = httpx.get(f"{base}/models", headers=headers, timeout=10)
    r.raise_for_status()
    ids = sorted({m.get("id", "") for m in r.json().get("data", []) if m.get("id")})
    return [{"name": i, "label": i, "reco": []} for i in ids]


def server_model_options(provider: str) -> list:
    """Models of the saved server, for the first display of the forms (empty when unreachable)."""
    base, key = server_target(provider)
    if not base:
        return []
    try:
        return list_server_models(provider, base, key)
    except Exception:
        return []


def test_server_connection(request: Request, provider: str, url: str = "", key: str = "") -> dict:
    """Checks the address (and key) typed in the form, without saving them; returns the models found."""
    if provider not in LLM_PROVIDERS:
        return {"ok": False, "message": t(request, "Unknown provider.")}
    if url.strip() and not re.match(r"https?://", url.strip()):
        return {"ok": False, "message": t(request, "An address must start with http:// or https://")}
    base, key = server_target(provider, url, key)
    if not base:
        return {"ok": False, "message": t(request, "Enter the server address.")}
    if provider == "openrouter" and not key:
        return {"ok": False, "message": t(request, "Enter the OpenRouter key.")}
    try:
        if provider == "openrouter":
            # The model list is public: check the key itself
            r = httpx.get(f"{OPENROUTER_URL}/key", headers={"Authorization": f"Bearer {key}"}, timeout=10)
            if r.status_code in (401, 403):
                return {"ok": False, "message": t(request, "The server refused the key.")}
            r.raise_for_status()
        models = list_server_models(provider, base, key)
    except httpx.HTTPStatusError as e:
        if e.response.status_code in (401, 403):
            return {"ok": False, "message": t(request, "The server refused the key.")}
        return {"ok": False, "message": t(request, "{url} refused the request: {detail}", url=base, detail=_error_detail(e.response))}
    except httpx.TimeoutException:
        return {"ok": False, "message": t(request, "No answer in time.")}
    except (httpx.HTTPError, OSError) as e:
        return {"ok": False, "message": t(request, "Connection failed: {detail}", detail=str(e)[:200])}
    except (ValueError, KeyError, TypeError, AttributeError):
        return {"ok": False, "message": t(request, "Unexpected answer: this is not an OpenAI-compatible API.")
                if provider != "ollama" else t(request, "Unexpected answer: is this an Ollama server?")}
    if provider == "ollama" and not models:
        msg = t(request, "Ollama answers at {url} but has no model yet: install one below.", url=base)
    else:
        msg = t(request, "{url} answers: {n} model(s) available.", url=base, n=len(models))
    return {"ok": True, "message": msg, "models": models}


def test_llm_connection(request: Request, provider: str, model: str, url: str = "", key: str = "") -> dict:
    """Checks that a provider is reachable and knows the model, with the values typed in the form
    (else the saved ones). Ollama: model installed (no generation, no model load).
    OpenAI-compatible and OpenRouter: one tiny completion."""
    import time
    model = (model or "").strip()
    if provider not in LLM_PROVIDERS:
        return {"ok": False, "message": t(request, "Unknown provider.")}
    if not model:
        return {"ok": False, "message": t(request, "No model selected.")}
    base, key = server_target(provider, url, key)
    start = time.monotonic()
    try:
        if provider == "ollama":
            r = httpx.get(f"{base}/api/tags", timeout=5)
            r.raise_for_status()
            names = {m.get("name", "") for m in r.json().get("models", [])}
            names |= {n[:-7] for n in names if n.endswith(":latest")}
            if model not in names:
                return {"ok": False, "message": t(request, "Ollama answers at {url}, but the model {model} is not installed: ollama pull {model}", url=base, model=model)}
            return {"ok": True, "message": t(request, "Ollama answers at {url} and the model {model} is installed.", url=base, model=model)}

        if provider == "openrouter" and not key:
            return {"ok": False, "message": t(request, "Enter the OpenRouter key.")}
        if not base:
            return {"ok": False, "message": t(request, "Enter the server address.")}
        headers = {"Authorization": f"Bearer {key}"} if key else {}
        if provider == "openrouter":
            headers["X-Title"] = "Mosaic"
        body = {"model": model, "messages": [{"role": "user", "content": "Reply with the single word OK."}],
                "max_tokens": 16, "temperature": 0}
        r = httpx.post(f"{base}/chat/completions", json=body, headers=headers, timeout=120)
        if r.status_code >= 400:
            return {"ok": False, "message": t(request, "{url} refused the request: {detail}", url=base, detail=_error_detail(r))}
        r.json()["choices"][0]
        return {"ok": True, "message": t(request, "{model} answered through {url} in {sec} s.", model=model, url=base,
                                         sec=f"{time.monotonic() - start:.1f}")}
    except httpx.TimeoutException:
        return {"ok": False, "message": t(request, "No answer in time.")}
    except (httpx.HTTPError, OSError) as e:
        return {"ok": False, "message": t(request, "Connection failed: {detail}", detail=str(e)[:200])}
    except (ValueError, KeyError, IndexError, TypeError):
        return {"ok": False, "message": t(request, "Unexpected answer: this is not an OpenAI-compatible API.")}


# ── Model download (Ollama /api/pull), followed by the forms ─────────────────
_PULLS: dict = {}
_PULLS_LOCK = threading.Lock()
# Ollama's wording when the disk of its server is full ("write …: no space left on device", ENOSPC…)
_DISK_FULL = re.compile(r"no space left|ENOSPC|disk (is )?full|(not enough|insufficient) (disk |free )?(space|storage)", re.I)


def _pull_failed(state: dict, error: str) -> None:
    state["error"] = error[:200]
    state["disk_full"] = bool(_DISK_FULL.search(error))


def _pull_worker(base: str, model: str) -> None:
    state = _PULLS[(base, model)]
    layers = {}
    try:
        timeout = httpx.Timeout(30, read=900)
        with httpx.stream("POST", f"{base}/api/pull", json={"model": model, "name": model, "stream": True}, timeout=timeout) as r:
            if r.status_code >= 400:
                r.read()
                _pull_failed(state, _error_detail(r))
                return
            for line in r.iter_lines():
                if not line.strip():
                    continue
                d = json.loads(line)
                if d.get("error"):
                    _pull_failed(state, str(d["error"]))
                    return
                if d.get("digest") and d.get("total"):
                    layers[d["digest"]] = (d.get("completed", 0), d["total"])
                state["status"] = d.get("status", "")
                state["completed"] = sum(c for c, _ in layers.values())
                state["total"] = sum(tot for _, tot in layers.values())
                if d.get("status") == "success":
                    state["done"] = True
    except Exception as e:
        _pull_failed(state, str(e))
    finally:
        state["running"] = False


def start_model_pull(base: str, model: str) -> dict:
    with _PULLS_LOCK:
        state = _PULLS.get((base, model))
        if state and state.get("running"):
            return state
        state = {"model": model, "running": True, "done": False, "error": "", "status": "", "completed": 0, "total": 0}
        _PULLS[(base, model)] = state
    threading.Thread(target=_pull_worker, args=(base, model), daemon=True).start()
    return state


def get_available_models() -> list:
    try:
        import urllib.request as _req
        import json as _j
        with _req.urlopen(ollama_url() + "/api/tags", timeout=3) as r:
            data = _j.loads(r.read())
        names = []
        for m in data.get("models", []):
            n = m.get("name", "")
            if n.endswith(":latest"):
                n = n[:-7]
            names.append(n)
        return sorted(names)
    except Exception:
        return []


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


def list_users() -> list[dict]:
    users = []
    if not config.USERS_DIR.exists():
        return users
    for d in sorted(config.USERS_DIR.iterdir()):
        if _is_user_dir(d):
            try:
                p = load_user(d.name)
            except storage.DamagedFileError:
                continue   # logged by storage.read_json; its own page explains it (issue #15)
            p["_dirname"] = d.name  # real folder name, used in URLs
            p["_latest"] = latest_newsletter(d.name)
            users.append(p)
    return users


ARCHIVE_HTML_RE = re.compile(r"\d{4}-\d{2}-\d{2}(-digest)?\.html")


def delivery_status(dirname: str) -> dict:
    """archives/<folder>/delivery.json written by the generator: {"2026-12-17": "sent" | "archived" | "failed"}."""
    f = config.DATA_DIR / "archives" / dirname / "delivery.json"
    try:
        data = json.loads(f.read_text(encoding="utf-8-sig"))
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def latest_newsletter(dirname: str):
    """Newest readable archive of a subscriber: {"file", "date", "digest", "status"} or None."""
    d = config.DATA_DIR / "archives" / dirname
    if not d.is_dir():
        return None
    files = sorted(f.name for f in d.glob("*.html") if ARCHIVE_HTML_RE.fullmatch(f.name))
    if not files:
        return None
    name = files[-1]
    stem = name[:-5]
    return {"file": name, "date": stem[:10], "digest": stem.endswith("-digest"),
            "status": delivery_status(dirname).get(stem, "")}


def category_names(feeds_data: dict) -> list[str]:
    return [c["name"] for c in feeds_data.get("categories", [])]


def unknown_categories(profile: dict, known: list[str]) -> list[str]:
    """Categories of a profile that feeds.json no longer has (deleted category, file edited by hand).
    Names compared ignoring case, as the generator does (issue #1)."""
    known_folded = {n.casefold() for n in known}
    return [c for c in (profile.get("categories") or []) if c and c.casefold() not in known_folded]


def remove_category_from_profiles(cat_name: str) -> list[str]:
    """Removes a deleted category from every profile: categories, display order, feed choices.
    Returns the profile files changed."""
    changed = []
    for user_dir in sorted(config.USERS_DIR.iterdir()) if config.USERS_DIR.is_dir() else []:
        if not _is_user_dir(user_dir):
            continue
        profile_file = user_dir / "profile.json"
        try:
            p = storage.read_json(profile_file)
        except (OSError, storage.DamagedFileError):
            continue   # a damaged profile is logged and left as it is
        modified = False
        for key in ("categories", "category_order"):
            if isinstance(p.get(key), list) and cat_name in p[key]:
                p[key] = [c for c in p[key] if c != cat_name]
                modified = True
        if isinstance(p.get("feed_overrides"), dict) and cat_name in p["feed_overrides"]:
            del p["feed_overrides"][cat_name]
            modified = True
        if modified:
            storage.write_json_atomic(profile_file, p)
            changed.append(f"users/{user_dir.name}/profile.json")
    return changed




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


# ── Routes ────────────────────────────────────────────────────────────────────

@app.get("/lang/{code}")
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


@app.get("/", response_class=HTMLResponse)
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
    })


# ── Feedback (issue #13): a pre-filled GitHub issue, Mosaic sends nothing itself ──
@app.get("/feedback", response_class=HTMLResponse)
def feedback_page(request: Request, kind: str = "feedback", _=Depends(verify)):
    return templates.TemplateResponse(request, "feedback.html", {
        "request": request,
        "kind": kind if kind in feedback.KINDS else "feedback",
        "details": feedback.details(load_env_models(), ollama_url()),
        "version": config.APP_VERSION,
    })


@app.post("/feedback")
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


@app.post("/feedback/dismiss")
def dismiss_feedback_invitation(_=Depends(verify)):
    feedback.close_invitation()
    return RedirectResponse("/", status_code=303)


def _parse_feed_errors(days: int = 7) -> dict:
    """Reads the logs of the last N days to find the feeds in error.

    Returns { feed_name: {"status": str, "last_seen": str, "reason": str, "occurrences": int} }.
    Matched line: `[WARN] Fetch error [RSS|YouTube] <feed_name>: <reason>`
    """
    health: dict[str, dict] = {}
    cutoff = datetime.datetime.now() - datetime.timedelta(days=days)

    log_files: list[Path] = []
    if LOG_FILE.exists():
        log_files.append(LOG_FILE)
    archive_dir = config.GIT_DIR / "log-archives"
    if archive_dir.exists():
        for f in sorted(archive_dir.glob("newsletter-*.log")):
            try:
                if datetime.datetime.fromtimestamp(f.stat().st_mtime) > cutoff:
                    log_files.append(f)
            except OSError:
                continue

    pattern = re.compile(
        r"^(?P<ts>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) "
        r"\[WARN\] Fetch error \[(?P<name>[^\]]+)\](?: (?P<yt_name>[^:]+?))? ?: (?P<reason>.+)$"
    )

    for log_file in log_files:
        try:
            for line in log_file.read_text(encoding="utf-8", errors="replace").splitlines():
                m = pattern.match(line)
                if not m:
                    continue
                try:
                    ts = datetime.datetime.strptime(m.group("ts"), "%Y-%m-%d %H:%M:%S")
                except ValueError:
                    continue
                if ts < cutoff:
                    continue
                # `[RSS] name` / `[YouTube] name` → the feed name follows the type
                name_in_log = m.group("name").strip()
                yt_name = (m.group("yt_name") or "").strip()
                feed_name = yt_name if name_in_log in ("RSS", "YouTube") and yt_name else name_in_log
                reason = m.group("reason").strip()
                # Short classification
                if "404" in reason:
                    status = "HTTP 404"
                elif "403" in reason:
                    status = "HTTP 403"
                elif "500" in reason or "502" in reason or "503" in reason:
                    status = "HTTP 5xx"
                elif "timed out" in reason.lower() or "timeout" in reason.lower():
                    status = "Timeout"
                elif "xml" in reason.lower() or "parse" in reason.lower():
                    status = "Parse error"
                else:
                    status = "Error"
                entry = health.get(feed_name)
                if entry is None or ts > entry["_last_dt"]:
                    health[feed_name] = {
                        "status": status,
                        "last_seen": ts.strftime("%Y-%m-%d %H:%M"),
                        "reason": reason[:120],
                        "occurrences": (entry["occurrences"] if entry else 0) + 1,
                        "_last_dt": ts,
                    }
                else:
                    entry["occurrences"] += 1
        except OSError:
            continue

    # Drop internal _last_dt before returning
    for v in health.values():
        v.pop("_last_dt", None)
    return health


# ─── Source languages (issue #11) ─────────────────────────────────────────────
_LANG_CODE_RE = re.compile(r"^([a-z]{2,3})(?:[-_][a-z0-9]{2,8})*$")


def language_code(value) -> str:
    """"fr-FR", "en_GB", "zh-Hans" → "fr", "en", "zh"; anything else → "" (same rule as the generator)."""
    m = _LANG_CODE_RE.match(str(value or "").strip().lower())
    return m.group(1) if m else ""


def feed_language_value(value) -> str:
    """Language stored for a feed: a code, "auto" (detected per item by the AI) or "" (the feed's own)."""
    v = str(value or "").strip().lower()
    return "auto" if v == "auto" else language_code(v)


def source_language_options(feeds_data: dict, extra=()) -> dict:
    """Languages offered on the pages: the newsletter languages, then those declared by the feeds
    (and any already chosen), with their name when known, else their code."""
    names = {**config.LANGUAGES, **config.OTHER_SOURCE_LANGUAGES}
    options = dict(config.LANGUAGES)
    declared = [f.get("language", "") for c in feeds_data.get("categories", []) for f in c.get("feeds", [])]
    for code in [*declared, *extra]:
        code = language_code(code)
        if code and code not in options:
            options[code] = names.get(code, code)
    return options


@app.get("/feeds", response_class=HTMLResponse)
def feeds_page(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    feed_health = _parse_feed_errors(days=7)
    reader_cats = [u.get("categories") or [] for u in list_users()]   # how many readers use each category
    return templates.TemplateResponse(request, "feeds.html", {
        "request": request,
        "categories": feeds_data.get("categories", []),
        "category_readers": {c["name"]: sum(1 for cats in reader_cats if c["name"] in cats)
                             for c in feeds_data.get("categories", [])},
        "feed_health": feed_health,
        "label_languages": {k: v for k, v in config.LANGUAGES.items() if k != "en"},
        "source_language_options": source_language_options(feeds_data, extra=config.OTHER_SOURCE_LANGUAGES),
        "version": config.APP_VERSION,
    })


@app.post("/feeds/category")
def add_category(
    request: Request,
    name: str = Form(...),
    emoji: str = Form("📁"),
    _=Depends(verify),
):
    data = load_feeds()
    if any(c["name"] == name for c in data["categories"]):
        raise HTTPException(status_code=400, detail="Category already exists")
    data["categories"].append({"name": name, "emoji": emoji, "feeds": []})
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): add category "{name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category “{name}” created.', name=name))}", status_code=303)


@app.post("/feeds/category/{cat_name}/rename")
async def rename_category(request: Request, cat_name: str, _=Depends(verify)):
    """Renames a category in feeds.json AND in every user profile; also saves the names shown in the
    newsletters of other languages ("labels": {"fr": "..."}, label_<code> fields; empty = the name itself)."""
    form = await request.form()
    new_name = str(form.get("new_name", "")).strip()
    if not new_name:
        raise HTTPException(status_code=400, detail="Empty name")
    data = load_feeds()
    cat = next((c for c in data["categories"] if c["name"] == cat_name), None)
    if cat is None:
        raise HTTPException(status_code=404, detail="Category not found")
    if new_name != cat_name and any(c["name"] == new_name for c in data["categories"]):
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'A category with this name already exists.'))}&toast_type=danger", status_code=303)
    labels = {code: str(form.get(f"label_{code}", "")).strip()[:80] for code in config.LANGUAGES if code != "en"}
    labels = {k: v for k, v in labels.items() if v}
    if labels:
        cat["labels"] = labels
    else:
        cat.pop("labels", None)
    cat["name"] = new_name
    save_feeds(data)
    if new_name == cat_name:
        git_utils.commit(f'feat(feeds): translations of the category "{cat_name}"', ["feeds.json"])
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category saved.'))}", status_code=303)

    # Update every user profile
    files_changed = ["feeds.json"]
    for user_dir in sorted(config.USERS_DIR.iterdir()):
        profile_file = user_dir / "profile.json"
        if not user_dir.is_dir() or not profile_file.exists():
            continue
        try:
            p = storage.read_json(profile_file)
        except (OSError, storage.DamagedFileError):
            continue   # a damaged profile is logged and left as it is
        modified = False
        # Update categories[]
        if p.get("categories"):
            new_cats = [new_name if c == cat_name else c for c in p["categories"]]
            if new_cats != p["categories"]:
                p["categories"] = new_cats
                modified = True
        # Update the display order
        if p.get("category_order") and cat_name in p["category_order"]:
            p["category_order"] = [new_name if c == cat_name else c for c in p["category_order"]]
            modified = True
        # Update the feed_overrides keys
        if p.get("feed_overrides") and cat_name in p["feed_overrides"]:
            p["feed_overrides"][new_name] = p["feed_overrides"].pop(cat_name)
            modified = True
        if modified:
            storage.write_json_atomic(profile_file, p)
            files_changed.append(f"users/{user_dir.name}/profile.json")

    git_utils.commit(
        f'feat(feeds): rename category "{cat_name}" → "{new_name}"',
        files_changed
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Category renamed to “{name}”.', name=new_name))}", status_code=303)


@app.post("/feeds/category/{cat_name}/delete")
def delete_category(request: Request, cat_name: str, _=Depends(verify)):
    data = load_feeds()
    data["categories"] = [c for c in data["categories"] if c["name"] != cat_name]
    save_feeds(data)
    # The readers lose it too, as a rename updates them (issue #1)
    profiles = remove_category_from_profiles(cat_name)
    git_utils.commit(
        f'feat(feeds): remove category "{cat_name}"',
        ["feeds.json", *profiles]
    )
    msg = t(request, 'Category “{name}” deleted.', name=cat_name)
    if profiles:
        msg += " " + t(request, "It was removed from {n} reader profile(s).", n=len(profiles))
    return RedirectResponse(f"/feeds?toast={quote(msg)}&toast_type=warning", status_code=303)


@app.post("/feeds/category/{cat_name}/feed")
def add_feed(
    request: Request,
    cat_name: str,
    feed_name: str = Form(...),
    feed_url: str = Form(...),
    feed_language: str = Form(""),
    _=Depends(verify),
):
    data = load_feeds()
    for cat in data["categories"]:
        if cat["name"] == cat_name:
            if any(f["url"] == feed_url for f in cat.get("feeds", [])):
                raise HTTPException(status_code=400, detail="Feed URL already exists")
            feed = {"name": feed_name, "url": feed_url}
            if feed_language_value(feed_language):
                feed["language"] = feed_language_value(feed_language)
            cat.setdefault("feeds", []).append(feed)
            break
    else:
        raise HTTPException(status_code=404, detail="Category not found")
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): add feed "{feed_name}" to category "{cat_name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Feed “{name}” added.', name=feed_name))}", status_code=303)


@app.post("/feeds/category/{cat_name}/feed/language")
def set_feed_language(request: Request, cat_name: str, feed_url: str = Form(...), language: str = Form(""), _=Depends(verify)):
    """Language of a feed (issue #11): a code, "auto" (detected per item by the AI) or empty (the feed's own)."""
    value = feed_language_value(language)
    if language.strip() and not value:
        return RedirectResponse(f"/feeds?toast={quote(t(request, 'Unknown language code: {code}', code=language.strip()[:20]))}&toast_type=danger", status_code=303)
    data = load_feeds()
    cat = next((c for c in data["categories"] if c["name"] == cat_name), None)
    feed = next((f for f in (cat or {}).get("feeds", []) if f.get("url") == feed_url), None)
    if feed is None:
        raise HTTPException(status_code=404, detail="Feed not found")
    if value:
        feed["language"] = value
    else:
        feed.pop("language", None)
    save_feeds(data)
    name = feed.get("name", feed_url)
    git_utils.commit(f'feat(feeds): language of "{name}" = {value or "from the feed"}', ["feeds.json"])
    msg = t(request, "Language of “{name}” saved.", name=name)
    return RedirectResponse(f"/feeds?toast={quote(msg)}", status_code=303)


@app.post("/feeds/category/{cat_name}/feed/delete")
def delete_feed(request: Request, cat_name: str, feed_url: str = Form(...), _=Depends(verify)):
    data = load_feeds()
    feed_name = feed_url
    for cat in data["categories"]:
        if cat["name"] == cat_name:
            for f in cat.get("feeds", []):
                if f["url"] == feed_url:
                    feed_name = f.get("name", feed_url)
            cat["feeds"] = [f for f in cat.get("feeds", []) if f["url"] != feed_url]
            break
    save_feeds(data)
    git_utils.commit(
        f'feat(feeds): remove feed from category "{cat_name}"',
        ["feeds.json"]
    )
    return RedirectResponse(f"/feeds?toast={quote(t(request, 'Feed “{name}” deleted.', name=feed_name))}&toast_type=warning", status_code=303)



_YT_CHANNEL_RE = re.compile(r"channel_id=(UC[\w-]+)")
_YT_URL_RE     = re.compile(r"youtube\.com/(?:channel|c|user)/(UC[\w-]+|[\w-]+)")
_YT_HANDLE_RE  = re.compile(r"youtube\.com/@([\w.-]+)")


def _extract_yt_channel_id(url: str) -> str | None:
    """Extracts the UC... channel_id from any YouTube URL."""
    m = _YT_CHANNEL_RE.search(url)
    if m:
        return m.group(1)
    m = _YT_URL_RE.search(url)
    if m and m.group(1).startswith("UC"):
        return m.group(1)
    return None


async def _yt_channel_info(url: str, request: Request = None) -> dict:
    """
    From a YouTube URL (channel, @handle, RSS),
    returns {"ok": True, "rss_url": ..., "name": ...} or {"ok": False, "error": ...}.
    """
    ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
    headers = {
        "User-Agent": ua,
        "Accept-Language": "en-US,en;q=0.9",
        # Skip the YouTube GDPR consent page (redirect to consent.youtube.com)
        "Cookie": "CONSENT=YES+cb; SOCS=CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiAjr2oBg",
    }

    channel_id = _extract_yt_channel_id(url)
    fetch_url  = url

    # Already an RSS URL: rebuild the channel URL to get the name
    if "feeds/videos.xml" in url and channel_id:
        fetch_url = f"https://www.youtube.com/channel/{channel_id}"

    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=15) as client:
            resp = await client.get(fetch_url, headers=headers)
            html = resp.text

        # Make sure we did not land on the consent page
        if "consent.youtube.com" in str(resp.url):
            return {"ok": False, "error": t(request, "YouTube asks for consent — the page cannot be reached")}

        # Name: og:title or <title>
        m = re.search(r'<meta[^>]+property=["\']og:title["\'][^>]+content=["\']([^"\']+)["\']', html)
        name = m.group(1).strip() if m else ""
        if not name:
            m = re.search(r"<title>([^<]+)</title>", html, re.IGNORECASE)
            name = m.group(1).replace(" - YouTube", "").strip() if m else ""

        # channel_id, if not found in the URL yet
        if not channel_id:
            for pattern in [
                r'"channelId"\s*:\s*"(UC[\w-]+)"',
                r'channel_id=(UC[\w-]+)',
                r'"externalId"\s*:\s*"(UC[\w-]+)"',
                r'/channel/(UC[\w-]+)',
            ]:
                m = re.search(pattern, html)
                if m:
                    channel_id = m.group(1)
                    break

        if not channel_id:
            return {"ok": False, "error": t(request, "Channel id not found. Try the /channel/UCxxxxxxx URL directly.")}

        rss_url = f"https://www.youtube.com/feeds/videos.xml?channel_id={channel_id}"
        return {"ok": True, "rss_url": rss_url, "name": name or channel_id}

    except Exception as e:
        return {"ok": False, "error": str(e)}


@app.post("/feeds/youtube-info")
async def youtube_info(request: Request, _=Depends(verify)):
    body = await request.json()
    url  = (body.get("url") or "").strip()
    if not url:
        return {"ok": False, "error": t(request, "Missing URL")}
    # Also accepts a bare UCxxxxxxxxx id
    if re.fullmatch(r"UC[\w-]+", url):
        url = f"https://www.youtube.com/channel/{url}"
    if not url.startswith("http"):
        return {"ok": False, "error": t(request, "Invalid URL")}
    return await _yt_channel_info(url, request)


@app.post("/feeds/test")
async def test_feed(request: Request, _=Depends(verify)):
    body = await request.json()
    url = body.get("url", "")
    # YouTube feeds cannot be tested over HTTP from this server (TLS fingerprinting).
    # Only the format is checked.
    if "youtube.com/feeds/videos.xml" in url:
        m = _YT_CHANNEL_RE.search(url)
        if m:
            return {"ok": True, "titles": [], "feed_title": f"YouTube channel {m.group(1)}"}
        return {"ok": False, "error": t(request, "Invalid YouTube URL (no channel_id)")}
    try:
        parsed = feedparser.parse(url)
        if not parsed.entries:
            # Retry with a browser User-Agent
            async with httpx.AsyncClient(follow_redirects=True, timeout=15) as client:
                resp = await client.get(url, headers={"User-Agent": "Mozilla/5.0 Newsletter-Bot/1.0"})
                parsed = feedparser.parse(resp.content)
        if not parsed.entries:
            return {"ok": False, "error": t(request, "Invalid or unreachable feed")}
        titles = [e.get("title", "(sans titre)") for e in parsed.entries[:3]]
        return {"ok": True, "titles": titles, "feed_title": parsed.feed.get("title", url), "language": language_code(parsed.feed.get("language", ""))}
    except Exception as e:
        return {"ok": False, "error": str(e)}


class _LinkParser(HTMLParser):
    """Extracts the <link rel="alternate" type="application/rss+xml|atom+xml"> tags."""
    def __init__(self):
        super().__init__()
        self.feeds: list[dict] = []

    def handle_starttag(self, tag, attrs):
        if tag != "link":
            return
        d = dict(attrs)
        if d.get("rel") == "alternate" and d.get("type", "") in (
            "application/rss+xml", "application/atom+xml"
        ):
            href = d.get("href", "").strip()
            if href:
                self.feeds.append({"url": href, "name": d.get("title", "").strip()})


async def _fetch_feed(url: str):
    """Fetch and parse RSS/Atom feed, retrying with browser UA if no entries found."""
    parsed = feedparser.parse(url)
    if not parsed.entries:
        try:
            async with httpx.AsyncClient(follow_redirects=True, timeout=15) as client:
                resp = await client.get(url, headers={"User-Agent": "Mozilla/5.0 Newsletter-Bot/1.0"})
                parsed = feedparser.parse(resp.content)
        except Exception:
            pass
    return parsed


@app.post("/feeds/detect")
async def detect_feed(request: Request, _=Depends(verify)):
    body = await request.json()
    url = body.get("url", "").strip()
    if not url:
        return {"ok": False, "error": t(request, "Missing URL")}

    # Step 1: the URL may already be a valid RSS feed (with a fallback User-Agent)
    parsed = await _fetch_feed(url)
    if parsed.entries:
        return {"ok": True, "feeds": [{"url": url, "name": parsed.feed.get("title", ""), "language": language_code(parsed.feed.get("language", ""))}]}

    # Step 2: fetch the HTML page and look for <link rel="alternate">
    headers = {"User-Agent": "Mozilla/5.0 (compatible; NewsletterDetector/1.0)"}
    try:
        async with httpx.AsyncClient(follow_redirects=True, timeout=10) as client:
            resp = await client.get(url, headers=headers)
            html_content = resp.text
    except Exception as e:
        return {"ok": False, "error": t(request, "Cannot reach the site: {e}", e=e)}

    link_parser = _LinkParser()
    try:
        link_parser.feed(html_content)
    except Exception:
        pass

    feeds = []
    for f in link_parser.feeds:
        abs_url = urljoin(url, f["url"])
        p = feedparser.parse(abs_url)
        name = f["name"] or p.feed.get("title", "") if not p.bozo else f["name"]
        feeds.append({"url": abs_url, "name": name or abs_url, "language": language_code(p.feed.get("language", ""))})

    if feeds:
        return {"ok": True, "feeds": feeds}

    # Step 3: try the usual paths
    base_url = f"{urlparse(url).scheme}://{urlparse(url).netloc}"
    for path in ["/feed", "/rss", "/feed.xml", "/rss.xml", "/atom.xml",
                 "/feeds/posts/default", "/feed/rss2"]:
        candidate = base_url + path
        p = feedparser.parse(candidate)
        if not p.bozo and p.entries:
            feeds.append({"url": candidate, "name": p.feed.get("title", candidate), "language": language_code(p.feed.get("language", ""))})
            break

    if feeds:
        return {"ok": True, "feeds": feeds}

    return {"ok": False, "error": t(request, "No RSS feed found on this site")}


# ── Import YouTube (OPML / ZIP Google Takeout) ───────────────────────────────

def _parse_csv(content: str) -> list[dict]:
    """Parses the Google Takeout CSV (current format): id, URL, title."""
    channels = []
    try:
        reader = csv.DictReader(content.splitlines())
        for row in reader:
            # Column names are in French or English depending on the account locale
            channel_id = (
                row.get("ID des chaînes") or row.get("Channel Id") or ""
            ).strip()
            title = (
                row.get("Titres des chaînes") or row.get("Channel Title") or ""
            ).strip()
            if channel_id.startswith("UC"):
                rss_url = f"https://www.youtube.com/feeds/videos.xml?channel_id={channel_id}"
                channels.append({"name": title or channel_id, "url": rss_url})
    except Exception:
        pass
    return channels


def _parse_opml(xml_content: str) -> list[dict]:
    """Extracts the YouTube channels from OPML content (old Takeout format)."""
    try:
        root = ET.fromstring(xml_content)
    except ET.ParseError:
        return []
    channels = []
    for outline in root.iter("outline"):
        url = outline.get("xmlUrl", "")
        if "youtube.com/feeds" in url:
            name = (outline.get("title") or outline.get("text") or "Unnamed channel").strip()
            channels.append({"name": name, "url": url})
    return channels


async def _extract_channels(file: UploadFile) -> list[dict]:
    """Accepts a Google Takeout ZIP (CSV or OPML), or a CSV, XML or OPML file."""
    data = await file.read()
    fname = (file.filename or "").lower()

    if fname.endswith(".zip"):
        try:
            with zipfile.ZipFile(io.BytesIO(data)) as zf:
                names = zf.namelist()
                # Prefer files whose name contains "abonnement" or "subscription"
                priority = sorted(
                    names,
                    key=lambda n: 0 if any(
                        k in n.lower() for k in ("abonnement", "subscription")
                    ) else 1,
                )
                for name in priority:
                    nl = name.lower()
                    if nl.endswith(".csv"):
                        content = zf.read(name).decode("utf-8", errors="replace")
                        channels = _parse_csv(content)
                        if channels:
                            return channels
                    elif nl.endswith((".xml", ".opml")):
                        content = zf.read(name).decode("utf-8", errors="replace")
                        channels = _parse_opml(content)
                        if channels:
                            return channels
        except zipfile.BadZipFile:
            return []
        return []

    if fname.endswith(".csv"):
        return _parse_csv(data.decode("utf-8", errors="replace"))

    return _parse_opml(data.decode("utf-8", errors="replace"))


@app.get("/feeds/import-youtube", response_class=HTMLResponse)
def import_youtube_page(request: Request, _=Depends(verify)):
    feeds_data = load_feeds()
    return templates.TemplateResponse(request, "import_youtube.html", {
        "request": request,
        "categories": [c["name"] for c in feeds_data.get("categories", [])],
        "version": config.APP_VERSION,
    })


@app.post("/feeds/import-youtube", response_class=HTMLResponse)
async def import_youtube_parse(
    request: Request,
    file: UploadFile = File(...),
    _=Depends(verify),
):
    channels = await _extract_channels(file)
    feeds_data = load_feeds()
    categories = [c["name"] for c in feeds_data.get("categories", [])]
    return templates.TemplateResponse(request, "import_youtube_assign.html", {
        "request": request,
        "channels": channels,
        "categories": categories,
        "channels_json": json.dumps(channels, ensure_ascii=False),
        "version": config.APP_VERSION,
    })


@app.post("/feeds/import-youtube/confirm")
async def import_youtube_confirm(request: Request, _=Depends(verify)):
    form = await request.form()
    channels = json.loads(form.get("channels_json", "[]"))

    data = load_feeds()
    added = skipped = 0

    for i, ch in enumerate(channels):
        if not form.get(f"sel_{i}"):
            continue
        cat_name = form.get(f"cat_{i}", "")
        if not cat_name:
            continue
        for cat in data["categories"]:
            if cat["name"] == cat_name:
                existing = [f["url"] for f in cat.get("feeds", [])]
                if ch["url"] not in existing:
                    cat.setdefault("feeds", []).append({"name": ch["name"], "url": ch["url"]})
                    added += 1
                else:
                    skipped += 1
                break

    save_feeds(data)
    if added > 0:
        git_utils.commit(
            f"feat(feeds): import {added} YouTube channels from subscriptions",
            ["feeds.json"],
        )
    return RedirectResponse(f"/feeds?yt_added={added}&yt_skipped={skipped}", status_code=303)


@app.get("/settings", response_class=HTMLResponse)
def settings_page(request: Request, plang: str = "", _=Depends(verify)):
    langs = prompt_languages()
    if plang not in langs:
        ui = i18n.lang_of(request)
        plang = ui if ui in langs else langs[0]
    env_models = load_env_models()
    env_thresholds = load_env_thresholds()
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
        "resumes_provider": env_models["DEFAULT_RESUMES_PROVIDER"],
        "model_resumes": env_models["OLLAMA_MODEL_RESUMES"],
        "available_models": get_available_models(),
        "openai_models": get_openai_models(),
        "openai_base_url": read_env_value("OPENAI_BASE_URL", ""),
        "default_score_threshold": env_thresholds["DEFAULT_SCORE_THRESHOLD"],
        "default_min_articles_kept": env_thresholds["DEFAULT_MIN_ARTICLES_KEPT"],
        "users_thresholds": users_thresholds,
        "s": current_settings(request),
        "version": config.APP_VERSION,
    })


@app.post("/settings/prompt/{kind}")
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


def fast_mode_updates(scoring: bool, resumes: bool) -> dict:
    """Fast mode per pass = no reasoning; scoring then gets SCORE_OFFSET=2 (marks about 2 points lower)."""
    return {"OLLAMA_THINK_SCORING": "false" if scoring else None, "SCORE_OFFSET": "2" if scoring else None,
            "OLLAMA_THINK_RESUMES": "false" if resumes else None}


def ollama_model_sets_ctx(model: str) -> Optional[bool]:
    """True if the Modelfile of this Ollama model sets num_ctx, False if not, None if unknown."""
    base, _k = server_target("ollama")
    try:
        r = httpx.post(f"{base}/api/show", json={"model": model, "name": model}, timeout=5)
        r.raise_for_status()
        return "num_ctx" in (r.json().get("parameters") or "")
    except Exception:
        return None


@app.post("/settings/context")
def save_settings_context(
    request: Request,
    num_ctx_scoring: int = Form(48000),
    num_ctx_resumes: int = Form(20480),
    _=Depends(verify),
):
    values = {"scoring": max(0, min(262144, num_ctx_scoring)), "resumes": max(0, min(262144, num_ctx_resumes))}
    settings_store.set_values({"OLLAMA_NUM_CTX_SCORING": str(values["scoring"]), "OLLAMA_NUM_CTX_RESUMES": str(values["resumes"])})
    # 0 = the model's own setting: harmful when the model's Modelfile sets no context (Ollama's small default then cuts the text)
    env = load_env_models()
    risky = [env[f"OLLAMA_MODEL_{p.upper()}"] for p in ("scoring", "resumes")
             if values[p] == 0 and env[f"DEFAULT_{p.upper()}_PROVIDER"] == "ollama"
             and ollama_model_sets_ctx(env[f"OLLAMA_MODEL_{p.upper()}"]) is False]
    if risky:
        msg = t(request, "Saved, but {models} sets no context in its Modelfile: with 0, Ollama will cut the text and the newsletter will degrade. Put back 48000 / 20480.", models=", ".join(dict.fromkeys(risky)))
        return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type=warning#context", status_code=303)
    return RedirectResponse(f"/settings?toast={quote(t(request, 'Context sizes saved.'))}&toast_type=success#context", status_code=303)


@app.post("/settings/models")
def save_settings_models(
    request: Request,
    scoring_provider: str = Form("ollama"),
    model_scoring: str = Form(...),
    resumes_provider: str = Form("ollama"),
    model_resumes: str = Form(...),
    fast_scoring: str = Form(""),
    fast_resumes: str = Form(""),
    fast_fields: str = Form(""),
    _=Depends(verify),
):
    if scoring_provider.strip() not in LLM_PROVIDERS or resumes_provider.strip() not in LLM_PROVIDERS:
        raise HTTPException(status_code=400, detail="Unknown provider")
    save_env_models(scoring_provider.strip(), model_scoring.strip(), resumes_provider.strip(), model_resumes.strip())
    if fast_fields:
        settings_store.set_values(fast_mode_updates(bool(fast_scoring), bool(fast_resumes)))
    return RedirectResponse(
        f"/settings?toast={quote(t(request, 'AI models saved.'))}&toast_type=success#models",
        status_code=303
    )


@app.post("/settings/test-llm")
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


@app.post("/settings/test-server")
def settings_test_server(
    request: Request,
    provider: str = Form("ollama"),
    url: str = Form(""),
    key: str = Form(""),
    _=Depends(verify),
):
    from fastapi.responses import JSONResponse
    return JSONResponse(test_server_connection(request, provider.strip(), url, key))


@app.post("/settings/ollama-pull")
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


@app.get("/settings/ollama-pull/size")
def settings_ollama_pull_size(model: str = "", _=Depends(verify)):
    """Download size announced before an install (asked for confirmation)."""
    from fastapi.responses import JSONResponse
    model = model.strip()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]{0,120}", model):
        return JSONResponse({"model": model, "size": None})
    return JSONResponse({"model": model, "size": ollama_model_size(model)})


@app.get("/settings/ollama-pull/status")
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


@app.post("/settings/thresholds")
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


@app.post("/settings/thresholds/{username}")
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


@app.get("/users/new", response_class=HTMLResponse)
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


@app.post("/users")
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
    storage.write_text_atomic(user_dir / "seen_articles.json", "[]")

    git_utils.commit(
        f"feat(users): create user {name}",
        [f"users/{dirname}/profile.json", f"users/{dirname}/seen_articles.json"]
    )
    if profile["delivery_time"]:
        cron_utils.update_newsletter_cron(list_users())
    if send_now:
        (config.DATA_DIR / f"generate-{dirname}").write_text(dirname, encoding="utf-8")
    if next.startswith("/setup/"):
        return RedirectResponse(next, status_code=303)
    return RedirectResponse(f"/users/{dirname}", status_code=303)


@app.post("/users/{username}/delete")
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
    git_utils.commit(
        f"feat(users): delete user {dirname}",
        files_to_remove if files_to_remove else [f"users/{dirname}"]
    )
    return RedirectResponse(f"/?toast={quote(t(request, 'User “{name}” deleted.', name=display_name))}&toast_type=warning", status_code=303)


@app.post("/users/{username}/rename")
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
    old_name = profile.get("name", old_dir)
    profile["name"] = new_name
    save_user(new_dir, profile)
    cron_utils.update_newsletter_cron(list_users())
    git_utils.commit(f"feat(users): rename {old_dir} to {new_dir}", [f"users/{old_dir}", f"users/{new_dir}"])
    return back(t(request, "“{old}” renamed to “{new}”.", old=old_name, new=new_name), "success", new_dir)


@app.get("/users/{username}", response_class=HTMLResponse)
def user_page(username: str, request: Request, _=Depends(verify)):
    dirname = _resolve_user_dir(username)
    profile = load_user(username)
    feeds_data = load_feeds()
    profile_description = load_profile_description(username)

    # Start time shown in the page
    delivery_time = profile.get("delivery_time", "")
    start_time_display = ""
    start = cron_utils.calc_start_time(delivery_time) if delivery_time else None
    if start:
        sh, sm = start
        start_time_display = f"{sh}h{sm:02d}"

    # Build cats_state for the feeds accordion
    all_cats_data = feeds_data.get("categories", [])
    enabled_cats = profile.get("categories") or []   # same reading as the generator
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
    seen_file = config.USERS_DIR / dirname / "seen_articles.json"
    seen_today_count = 0
    seen_total_count = 0
    if seen_file.exists():
        try:
            seen_data = json.loads(seen_file.read_text(encoding="utf-8-sig"))
            seen_total_count = len(seen_data)
            seen_today_count = sum(1 for e in seen_data if e.get("date") == today_str)
        except Exception:
            pass

    opens_stats: dict = {}
    if settings_store.get("CF_API_TOKEN") and settings_store.get("CF_KV_NAMESPACE_ID"):
        today = datetime.date.today()
        kv_base = (f"https://api.cloudflare.com/client/v4/accounts/{settings_store.get('CF_ACCOUNT_ID')}"
                   f"/storage/kv/namespaces/{settings_store.get('CF_KV_NAMESPACE_ID')}/values")
        headers = {"Authorization": f"Bearer {settings_store.get('CF_API_TOKEN')}"}
        for i in range(7):
            date = (today - datetime.timedelta(days=i)).strftime("%Y-%m-%d")
            try:
                r = httpx.get(f"{kv_base}/{username}:{date}", headers=headers, timeout=3)
                if r.status_code == 200:
                    entries = r.json()
                    if entries:
                        opens_stats[date] = {
                            "count": len(entries),
                            "first": entries[0]["opened_at"][:16].replace("T", " "),
                        }
            except Exception:
                pass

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
        "a_retenir_min": config.A_RETENIR_MIN,
        "a_retenir_max_allowed": config.A_RETENIR_MAX,
        "start_time_display": start_time_display,
        "generation_buffer": cron_utils.GENERATION_BUFFER_MINUTES,
        "execution_history": execution_history,
        "latest": latest_newsletter(dirname),
        "seen_today_count": seen_today_count,
        "seen_total_count": seen_total_count,
        "today_str": today_str,
        "opens_stats": opens_stats,
        "or_scoring_model": profile.get("or_scoring_model", ""),
        "or_resumes_model": profile.get("or_resumes_model", ""),
        "or_enabled": profile.get("or_enabled", False),
        "or_provider": profile.get("or_provider", "openrouter"),
        "or_mode": profile.get("or_mode", "replace"),
        "openai_base_url": read_env_value("OPENAI_BASE_URL", ""),
    })


@app.post("/users/{username}")
def save_user_profile(
    request: Request,
    username: str,
    email: str = Form(...),
    enabled: Optional[str] = Form(None),
    max_per_cat: int = Form(6),
    a_retenir_max: int = Form(config.A_RETENIR_DEFAULT),
    max_videos_per_cat: int = Form(3),
    language: str = Form(""),
    delivery_time: str = Form(""),
    feeds_selected: list[str] = Form(default=[]),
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
    or_resumes_model: Optional[str] = Form(default=""),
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
    profile["a_retenir_max"] = _clamp_a_retenir(a_retenir_max)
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
    profile["or_resumes_model"] = (or_resumes_model or "").strip()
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
        toast = "⚡ " + t(request, "Profile saved. Generation for {name} started — ready in ~{n} min.", name=profile.get("name", dirname), n=cron_utils.GENERATION_BUFFER_MINUTES)
        return RedirectResponse(f"/users/{username}?toast={quote(toast)}&toast_type=info", status_code=303)
    return RedirectResponse(f"/users/{username}?toast={quote(t(request, 'Profile saved.'))}", status_code=303)


@app.post("/users/{username}/or_enabled")
def toggle_or_enabled(
    username: str,
    or_enabled: Optional[str] = Form(None),
    _=Depends(verify),
):
    profile = load_user(username)
    profile["or_enabled"] = or_enabled == "on"
    save_user(username, profile)
    git_utils.commit(
        f"fix(users): toggle or_enabled={profile['or_enabled']} pour {username}",
        [f"users/{_resolve_user_dir(username)}/profile.json"],
    )
    from fastapi.responses import JSONResponse
    return JSONResponse({"or_enabled": profile["or_enabled"]})


@app.post("/users/{username}/generate")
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
    toast = quote("⚡ " + t(request, "Generation for {name} started — ready in ~{n} min.", name=display_name, n=cron_utils.GENERATION_BUFFER_MINUTES))
    if from_page == "dashboard":
        return RedirectResponse(f"/?toast={toast}&toast_type=info", status_code=303)
    return RedirectResponse(f"/users/{username}?toast={toast}&toast_type=info", status_code=303)



@app.post("/users/{username}/seen/clear-today")
def clear_today_seen(request: Request, username: str, _=Depends(verify)):
    dirname = _resolve_user_dir(username)
    # The worker rewrites this file at the end of a generation: waiting avoids one write erasing the other (issue #15)
    if user_job_pending(dirname):
        raise HTTPException(status_code=409, detail=t(request, "A generation of this subscriber is queued or running: clear the memory once it is finished."))
    seen_file = config.USERS_DIR / dirname / "seen_articles.json"
    if not seen_file.exists():
        return {"cleared": 0, "remaining": 0}
    today_str = datetime.date.today().isoformat()
    data = storage.read_json(seen_file)
    data = data if isinstance(data, list) else []
    kept = [e for e in data if isinstance(e, dict) and e.get("date") != today_str]
    storage.write_json_atomic(seen_file, kept)
    return {"cleared": len(data) - len(kept), "remaining": len(kept)}


@app.get("/api/status")
def api_status(_=Depends(verify)):
    default = {"queue": [], "running": None, "running_since": None}
    queue_file = config.DATA_DIR / "queue.json"
    if not queue_file.exists():
        return default
    try:
        return json.loads(queue_file.read_text())
    except Exception:
        return default


@app.get("/users/{username}/reports/{filename}")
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


@app.get("/users/{username}/execution/{timestamp}/report")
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

@app.get("/users/{username}/execution/{timestamp}/logs")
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

@app.get("/users/{username}/archives/{filename}")
def view_archive(username: str, filename: str, _=Depends(verify)):
    """Shows an archived newsletter in the browser (sent or not)."""
    if not ARCHIVE_HTML_RE.fullmatch(filename):
        raise HTTPException(status_code=400, detail="Invalid file name")
    dirname = _resolve_user_dir(username)
    archive_path = config.DATA_DIR / "archives" / dirname / filename
    if not archive_path.exists():
        raise HTTPException(status_code=404, detail="Archive not found")
    return HTMLResponse(archive_path.read_text(encoding="utf-8-sig", errors="replace"))




@app.post("/users/{username}/description")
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


def _config_problems(request: Request, dirname: Optional[str] = None) -> list:
    """Problems of the configuration check (issue #21), in the language of the page."""
    lang = i18n.lang_of(request)
    found = config_check.check_all()["problems"]
    if dirname is not None:
        found = [p for p in found if p["user"] == dirname]
    return [dict(p, text=config_check.text(p, lang)) for p in found]


@app.get("/api/logs/levels")
def api_logs_levels(_=Depends(verify)):
    """Number of WARN and ERROR lines in the current log (Logs page, issue #21)."""
    counts = {"warn": 0, "error": 0}
    try:
        with LOG_FILE.open(encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if "[ERROR]" in line:
                    counts["error"] += 1
                elif "[WARN]" in line:
                    counts["warn"] += 1
    except OSError:
        pass
    return counts


def _read_problem_lines(n: int = 200):
    """The last n WARN and ERROR lines, with their line numbers in the file (Logs page filter, issue #21)."""
    try:
        lines = LOG_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return {"lines": [], "indexes": [], "cursor": 0, "total": 0}
    picked = [(i, l) for i, l in enumerate(lines) if "[ERROR]" in l or "[WARN]" in l][-n:]
    return {"lines": [l for _, l in picked], "indexes": [i for i, _ in picked],
            "cursor": picked[0][0] if picked else len(lines), "total": len(lines)}


def _read_log_lines(n: int = 200):
    if not LOG_FILE.exists():
        return {"lines": [], "cursor": 0, "total": 0}
    try:
        lines = LOG_FILE.read_text(encoding="utf-8", errors="replace").splitlines()
        total = len(lines)
        start = max(0, total - n)
        return {"lines": lines[start:], "cursor": start, "total": total}
    except Exception:
        return {"lines": [], "cursor": 0, "total": 0}

# ── Page Logs ─────────────────────────────────────────────────────────────────
def _fetch_tracking_data(days: int = 30) -> dict:
    """Reads the opens of the last N days from Cloudflare Workers KV."""
    if not settings_store.get("CF_API_TOKEN") or not settings_store.get("CF_KV_NAMESPACE_ID"):
        return {}
    headers = {"Authorization": f"Bearer {settings_store.get('CF_API_TOKEN')}"}
    base = (f"https://api.cloudflare.com/client/v4/accounts/{settings_store.get('CF_ACCOUNT_ID')}"
            f"/storage/kv/namespaces/{settings_store.get('CF_KV_NAMESPACE_ID')}")
    today = datetime.date.today()
    date_set = {(today - datetime.timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days)}
    try:
        r = httpx.get(f"{base}/keys", headers=headers, timeout=5)
        all_keys = [k["name"] for k in r.json().get("result", [])]
    except Exception:
        return {}
    relevant = [k for k in all_keys if ":" in k and k.split(":", 1)[1] in date_set]
    if not relevant:
        return {}
    from concurrent.futures import ThreadPoolExecutor

    def _get(key):
        try:
            rr = httpx.get(f"{base}/values/{key}", headers=headers, timeout=3)
            return key, rr.json() if rr.status_code == 200 else []
        except Exception:
            return key, []

    data: dict = {}
    with ThreadPoolExecutor(max_workers=8) as ex:
        for key, entries in ex.map(_get, relevant):
            if not entries:
                continue
            username, date = key.split(":", 1)
            data.setdefault(username, {})[date] = {
                "count": len(entries),
                "first": entries[0]["opened_at"][:16].replace("T", " ") + " UTC",
                "times": [e["opened_at"][:16].replace("T", " ") + " UTC" for e in entries],
            }
    return data


_PALETTE = ["#4361ee", "#7209b7", "#f72585", "#4cc9f0", "#06d6a0", "#fb8500"]
_DOW_NAMES = ["Lun", "Mar", "Mer", "Jeu", "Ven", "Sam", "Dim"]


@app.get("/tracking", response_class=HTMLResponse)
def tracking_page(request: Request, days: int = 30, _=Depends(verify)):
    users = list_users()
    tracking = _fetch_tracking_data(days)
    today = datetime.date.today()
    date_list = []
    for i in range(days):
        d = today - datetime.timedelta(days=i)
        date_list.append({
            "str": d.strftime("%Y-%m-%d"),
            "dow": d.weekday(),
            "dow_name": _DOW_NAMES[d.weekday()],
            "is_weekend": d.weekday() >= 5,
        })
    palette_map = {u["name"][0].upper(): _PALETTE[i % len(_PALETTE)] for i, u in enumerate(users)}
    for i, u in enumerate(users):
        uname = u["name"].lower()
        u_data = tracking.get(uname, {})
        u["total_opens"] = sum(v["count"] for v in u_data.values())
        cutoff_7d = (today - datetime.timedelta(days=7)).strftime("%Y-%m-%d")
        u["opens_7d"] = sum(v["count"] for k, v in u_data.items() if k >= cutoff_7d)
        u["last_open"] = max(u_data.keys()) if u_data else None
        u["color"] = _PALETTE[i % len(_PALETTE)]
    return templates.TemplateResponse(request, "tracking.html", {
        "request": request,
        "version": config.APP_VERSION,
        "users": users,
        "tracking": tracking,
        "date_list": date_list,
        "days": days,
    })


@app.get("/api/tracking")
def api_tracking(days: int = 30, _=Depends(verify)):
    return _fetch_tracking_data(days)


@app.get("/logs", response_class=HTMLResponse)
def logs_page(request: Request, _=Depends(verify)):
    return templates.TemplateResponse(request, "logs.html", {"request": request, "version": config.APP_VERSION})

@app.get("/api/logs")
def api_logs(n: int = 200, level: str = "all", _=Depends(verify)):
    if level == "problems":
        return _read_problem_lines(n)
    return _read_log_lines(n)

@app.post("/api/logs/archive")
def api_logs_archive(_=Depends(verify)):
    if not LOG_FILE.exists():
        return {"archived": False, "reason": "log file not found"}
    try:
        archive_dir = config.DATA_DIR / "log-archives"
        archive_dir.mkdir(parents=True, exist_ok=True)
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        archive_path = archive_dir / f"newsletter-{ts}.log"
        content = LOG_FILE.read_text(encoding="utf-8", errors="replace")
        archive_path.write_text(content, encoding="utf-8")
        LOG_FILE.write_text("", encoding="utf-8")
        return {"archived": True, "file": archive_path.name, "lines": len(content.splitlines())}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))


# ── Instance settings and first-run wizard ───────────────────────────────────
# The wizard (/setup/1..6; the account is created before it, on /welcome) and the Settings page post to the same /settings/<part> handlers;
# "next" tells where to go afterwards. Every value lands in .env (settings_store).

SETUP_STEPS = 6


def _after_save(request: Request, next_url: str, anchor: str, msg: str, kind: str = "success"):
    if next_url.startswith("/setup/"):
        return RedirectResponse(f"{next_url}?toast={quote(msg)}&toast_type={kind}", status_code=303)
    return RedirectResponse(f"/settings?toast={quote(msg)}&toast_type={kind}#{anchor}", status_code=303)


def _back_with_error(request: Request, next_url: str, anchor: str, msg: str, stay: str):
    target = stay if next_url.startswith("/setup/") else ""
    return _after_save(request, target or next_url, anchor, msg, "danger")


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


def current_settings(request: Request) -> dict:
    """Everything the shared settings forms show (secrets: only whether they are set)."""
    import zoneinfo
    get = settings_store.get
    models = load_env_models()
    provider = models["DEFAULT_SCORING_PROVIDER"]
    server_models = server_model_options(provider) if provider in LLM_PROVIDERS else []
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
        "model_resumes": models["OLLAMA_MODEL_RESUMES"],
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
        "num_ctx_resumes": settings_store.get_int("OLLAMA_NUM_CTX_RESUMES", 20480),
        # Fast mode = no reasoning, one switch per pass (default: reasoning on)
        "fast_scoring": get("OLLAMA_THINK_SCORING").lower() == "false",
        "fast_resumes": get("OLLAMA_THINK_RESUMES").lower() == "false",
        "smtp_host": get("SMTP_HOST"),
        "smtp_port": get("SMTP_PORT", "587"),
        "smtp_security": get("SMTP_SECURITY", "starttls"),
        "smtp_user": get("SMTP_USER"),
        "smtp_password_set": settings_store.is_set("SMTP_PASSWORD"),
        "mail_from": get("MAIL_FROM"),
        "mail_from_name": get("MAIL_FROM_NAME", "Mosaic"),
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


def _setup_summary(request: Request, s: dict) -> list:
    lang_label = i18n.SUPPORTED.get(s["ui_language"], s["ui_language"])
    model_info = f'{s["provider"]} — {s["model_scoring"]} / {s["model_resumes"]}'
    if s["provider"] == "ollama":
        model_info += f' — {s["ollama_url"]}'
        if s["num_thread"]:
            model_info += " — " + t(request, "{n} threads", n=s["num_thread"])
    return [
        (True, t(request, "Language and region"),
         f'{lang_label} · {config.LANGUAGES.get(s["default_language"], s["default_language"])} · {s["timezone"]}', "/setup/1"),
        (True, t(request, "Administrator account"), s["username"], "/settings#security"),
        (bool(s["model_scoring"] and s["model_resumes"]), t(request, "AI engine"), model_info, "/setup/2"),
        (s["mail_ready"], t(request, "E-mails"),
         (f'{s["smtp_host"] or "msmtp"} — {s["mail_from"]}') if s["mail_ready"] else t(request, "Not set: newsletters are only archived"), "/setup/3"),
        (s["feeds_count"] > 0, t(request, "Feeds"), t(request, "{c} categories, {f} feeds", c=s["feeds_cat_count"], f=s["feeds_count"]), "/setup/4"),
        (bool(s["subscribers"]), t(request, "Subscribers"), ", ".join(s["subscribers"]) or t(request, "None yet"), "/setup/5"),
    ]


def password_error(request: Request, password: str, password2: str) -> str:
    if len(password) < 10:
        return t(request, "The password needs 10 characters at least.")
    if password != password2:
        return t(request, "The two passwords differ.")
    return ""


def _welcome(request: Request, **extra):
    return templates.TemplateResponse(request, "welcome.html", {
        "request": request, "setup_mode": True, "version": config.APP_VERSION,
        "open": settings_store.welcome_open(), "minutes": settings_store.welcome_window_minutes(),
        "username": settings_store.username(), **extra})


@app.get("/welcome", response_class=HTMLResponse)
def welcome_page(request: Request):
    """First run, no account: the first visitor creates it (no sign-in), within the window after the start."""
    if settings_store.password_mode() != "none":
        return RedirectResponse("/", status_code=303)
    return _welcome(request)


@app.post("/welcome", response_class=HTMLResponse)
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
    return _welcome(request, created=username)


@app.get("/setup", response_class=HTMLResponse)
def setup_start(_=Depends(verify)):
    return RedirectResponse("/setup/1", status_code=303)


@app.get("/setup/{step}", response_class=HTMLResponse)
def setup_page(request: Request, step: int, _=Depends(verify)):
    if step < 1 or step > SETUP_STEPS:
        return RedirectResponse("/setup/1", status_code=303)
    s = current_settings(request)
    if step == SETUP_STEPS:
        s["summary"] = _setup_summary(request, s)
    return templates.TemplateResponse(request, "setup.html", {
        "request": request, "step": step, "s": s, "setup_mode": True, "version": config.APP_VERSION,
    })


@app.post("/setup/feeds")
def setup_feeds(request: Request, mode: str = Form("example"), categories: list[str] = Form(default=[]), _=Depends(verify)):
    if mode == "example":
        example = _example_feeds()
        keep = set(categories)
        save_feeds({**example, "categories": [c for c in example.get("categories", []) if c["name"] in keep]})
    elif mode == "empty":
        save_feeds({"categories": []})
    git_utils.commit("feat(feeds): feeds chosen in the setup wizard", ["feeds.json"])
    return RedirectResponse("/setup/5", status_code=303)


@app.post("/setup/finish")
def setup_finish(_=Depends(verify)):
    settings_store.set_values({"SETUP_COMPLETED": "true"})
    return RedirectResponse("/", status_code=303)


@app.post("/settings/general")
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


@app.post("/update/dismiss")
def dismiss_update(version: str = Form(""), _=Depends(verify)):
    """Hides the new release banner of the dashboard until the next release (issue #9)."""
    update_check.dismiss(version)
    return RedirectResponse("/", status_code=303)


@app.post("/settings/security")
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
    return _after_save(request, next, "security", t(request, "Account saved."))


@app.post("/settings/ai-engine")
def save_settings_ai_engine(
    request: Request,
    provider: str = Form(""),
    model_scoring: str = Form(""),
    model_resumes: str = Form(""),
    ollama_url_value: str = Form("", alias="ollama_url"),
    openai_base_url: str = Form(""),
    openai_api_key: str = Form(""),
    clear_openai_api_key: str = Form(""),
    openrouter_api_key: str = Form(""),
    clear_openrouter_api_key: str = Form(""),
    num_thread: int = Form(0),
    num_ctx_scoring: Optional[int] = Form(None),   # Advanced settings; kept when absent (wizard)
    num_ctx_resumes: Optional[int] = Form(None),
    fast_scoring: str = Form(""),
    fast_resumes: str = Form(""),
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
    if num_ctx_resumes is not None:
        updates["OLLAMA_NUM_CTX_RESUMES"] = str(max(0, min(262144, num_ctx_resumes)))
    if fast_fields or fast_mode:
        updates.update(fast_mode_updates(bool(fast_scoring or fast_mode), bool(fast_resumes or fast_mode)))
    for key, value, clear in (("OPENAI_API_KEY", openai_api_key, clear_openai_api_key),
                              ("OPENROUTER_API_KEY", openrouter_api_key, clear_openrouter_api_key)):
        if clear:
            updates[key] = ""
        elif value.strip():
            updates[key] = value.strip()
    if next.startswith("/setup/") and not provider:
        return _back_with_error(request, next, "engine", t(request, "Choose where the AI runs."), "/setup/2")
    if provider:
        if provider not in LLM_PROVIDERS or not model_scoring.strip() or not model_resumes.strip():
            return _back_with_error(request, next, "engine", t(request, "Choose a provider and both models."), "/setup/2")
        updates.update({"DEFAULT_SCORING_PROVIDER": provider, "OLLAMA_MODEL_SCORING": model_scoring.strip(),
                        "DEFAULT_RESUMES_PROVIDER": provider, "OLLAMA_MODEL_RESUMES": model_resumes.strip()})
    try:
        settings_store.set_values(updates)
    except ValueError:
        return _back_with_error(request, next, "engine", t(request, "Invalid value."), "/setup/2")
    return _after_save(request, next, "engine", t(request, "AI engine saved."))


@app.post("/settings/mail")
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
    next: str = Form(""),
    _=Depends(verify),
):
    if smtp_port.strip() and not smtp_port.strip().isdigit():
        return _back_with_error(request, next, "mail", t(request, "Invalid port."), "/setup/3")
    updates = {
        "SMTP_HOST": smtp_host.strip(),
        "SMTP_PORT": smtp_port.strip() or "587",
        "SMTP_SECURITY": smtp_security if smtp_security in ("starttls", "ssl", "none") else "starttls",
        "SMTP_USER": smtp_user.strip(),
        "MAIL_FROM": mail_from.strip(),
        "MAIL_FROM_NAME": mail_from_name.strip(),
    }
    if clear_smtp_password:
        updates["SMTP_PASSWORD"] = ""
    elif smtp_password:
        updates["SMTP_PASSWORD"] = smtp_password
    try:
        settings_store.set_values(updates)
    except ValueError:
        return _back_with_error(request, next, "mail", t(request, "Invalid value."), "/setup/3")
    return _after_save(request, next, "mail", t(request, "E-mail settings saved."))


@app.post("/settings/test-mail")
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
