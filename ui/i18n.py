"""UI localisation.

Templates and Python code are written in English; the English text is the translation key.
Other languages live in locales/<code>.json as { "English text": "translated text" }.
A missing entry falls back to English. Placeholders use str.format: _("Hello {name}", name=x).

Language choice: cookie "mosaic_lang" (set by /lang/<code>, no sign-in needed), otherwise UI_LANGUAGE of .env,
and while that is not set (first run) the browser language (Accept-Language); English by default.
"""
import json
from pathlib import Path

from jinja2 import pass_context

LOCALES_DIR = Path(__file__).parent / "locales"
SUPPORTED = {"en": "English", "fr": "Français"}
COOKIE = "mosaic_lang"


def _load_catalogs() -> dict:
    catalogs = {}
    for code in SUPPORTED:
        f = LOCALES_DIR / f"{code}.json"
        if f.exists():
            data = json.loads(f.read_text(encoding="utf-8"))
            catalogs[code] = {k: v for k, v in data.items() if not k.startswith("_")}
    return catalogs


CATALOGS = _load_catalogs()


def browser_lang(request) -> str:
    """First supported language of the Accept-Language header, by preference order ("" when none)."""
    header = (request.headers.get("accept-language") or "") if request is not None else ""
    prefs = []
    for i, part in enumerate(header.split(",")):
        bits = part.strip().split(";")
        code = bits[0].strip().lower().split("-")[0]
        q = 1.0
        for b in bits[1:]:
            b = b.strip()
            if b.startswith("q="):
                try:
                    q = float(b[2:])
                except ValueError:
                    q = 0.0
        if code in SUPPORTED and q > 0:
            prefs.append((-q, i, code))
    return min(prefs)[2] if prefs else ""


def default_lang(request=None) -> str:
    """UI_LANGUAGE of .env; while it is not set (first run), the browser language; otherwise English."""
    import settings_store
    code = settings_store.get("UI_LANGUAGE", "").strip().lower()
    if code in SUPPORTED:
        return code
    return browser_lang(request) or "en"


def lang_of(request) -> str:
    if request is not None:
        code = (request.cookies.get(COOKIE) or "").strip().lower()
        if code in SUPPORTED:
            return code
    return default_lang(request)


def gettext(lang: str, msg: str, **kw) -> str:
    text = CATALOGS.get(lang, {}).get(msg, msg)
    if kw:
        try:
            return text.format(**kw)
        except (KeyError, IndexError, ValueError):
            return msg.format(**kw)
    return text


def t(request, msg: str, **kw) -> str:
    """Translate for the language of this request (Python side)."""
    return gettext(lang_of(request), msg, **kw)


@pass_context
def jinja_gettext(ctx, msg: str, **kw) -> str:
    return gettext(lang_of(ctx.get("request")), msg, **kw)


@pass_context
def jinja_lang(ctx) -> str:
    return lang_of(ctx.get("request"))


def install(templates) -> None:
    """Registers _() and ui_lang() in a Jinja2Templates environment."""
    templates.env.globals["_"] = jinja_gettext
    templates.env.globals["ui_lang"] = jinja_lang
    templates.env.globals["ui_languages"] = SUPPORTED
