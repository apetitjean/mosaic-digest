"""AI engine side of the settings and the wizard: models of .env, servers (Ollama, OpenAI-compatible, OpenRouter), connection tests, model installs."""
import json
import os
import re
import threading
from typing import Optional
import httpx
from fastapi import Request
import config
import settings_store
from i18n import t
from core import ollama_url, read_env_value

def load_env_models() -> dict:
    return {
        "DEFAULT_SCORING_PROVIDER": settings_store.get("DEFAULT_SCORING_PROVIDER", "ollama"),
        "DEFAULT_SUMMARIES_PROVIDER": settings_store.get("DEFAULT_SUMMARIES_PROVIDER", "ollama"),
        "OLLAMA_MODEL_SCORING": settings_store.get("OLLAMA_MODEL_SCORING", "gemma4:e4b"),
        "OLLAMA_MODEL_SUMMARIES": settings_store.get("OLLAMA_MODEL_SUMMARIES", "gemma4:e2b"),
    }


def save_env_models(scoring_provider: str, scoring_model: str, summaries_provider: str, summaries_model: str):
    settings_store.set_values({
        "DEFAULT_SCORING_PROVIDER": scoring_provider, "OLLAMA_MODEL_SCORING": scoring_model,
        "DEFAULT_SUMMARIES_PROVIDER": summaries_provider, "OLLAMA_MODEL_SUMMARIES": summaries_model,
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
MODEL_RECO = {"scoring": "gemma4:e4b", "summaries": "gemma4:e2b"}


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
        r = httpx.post(f"{base}/chat/completions", json=body, headers=headers, timeout=httpx.Timeout(120, connect=10))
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


def fast_mode_updates(scoring: bool, summaries: bool) -> dict:
    """Fast mode per pass = no reasoning. SCORE_OFFSET moves only when the switch of the scoring changes: turned on
    with no offset, it gets the suggested value (stricter marks); turned off, only that value is removed. Any other
    value is the administrator's choice (Settings > Advanced settings) and stays."""
    updates = {"OLLAMA_THINK_SCORING": "false" if scoring else None,
               "OLLAMA_THINK_SUMMARIES": "false" if summaries else None}
    was_on = settings_store.get("OLLAMA_THINK_SCORING", "").lower() == "false"
    offset = settings_store.get_int("SCORE_OFFSET", 0)
    if scoring and not was_on and offset == 0:
        updates["SCORE_OFFSET"] = str(config.SCORE_OFFSET_FAST)
    elif not scoring and was_on and offset == config.SCORE_OFFSET_FAST:
        updates["SCORE_OFFSET"] = None
    return updates


def model_size_class(provider: str, model: str) -> str:
    """small (up to about 3 billion parameters), medium (4 to 9), large (more, or a cloud model whose name gives
    no size), unknown. Read from the name: "gemma4:e2b", "qwen3-4b-2.5gb"… (the size on disk, "gb", is ignored)."""
    m = re.search(r"(?i)(?<![\d.a-z])[a-z]?(\d+(?:\.\d+)?)b(?![a-z\d])", (model or "").split("/")[-1])
    if m:
        size = float(m.group(1))
        return "small" if size <= 3 else "medium" if size <= 9 else "large"
    return "large" if provider == "openrouter" else "unknown"


def scoring_models_by_size(users: list) -> dict:
    """Scoring models in use (global setting and subscribers' own), by size class, for the advice on the batch size."""
    env = load_env_models()
    used = {(env["DEFAULT_SCORING_PROVIDER"], env["OLLAMA_MODEL_SCORING"])}
    for u in users:
        if not u.get("enabled", True):
            continue
        if u.get("model_scoring"):
            used.add((env["DEFAULT_SCORING_PROVIDER"], u["model_scoring"]))
        if u.get("or_enabled") and u.get("or_scoring_model"):
            used.add((u.get("or_provider") or "openrouter", u["or_scoring_model"]))
    result = {"small": [], "medium": [], "large": [], "unknown": []}
    for provider, model in sorted(used):
        if model:
            result[model_size_class(provider, model)].append(model)
    return result


def ollama_model_sets_ctx(model: str) -> Optional[bool]:
    """True if the Modelfile of this Ollama model sets num_ctx, False if not, None if unknown."""
    base, _k = server_target("ollama")
    try:
        r = httpx.post(f"{base}/api/show", json={"model": model, "name": model}, timeout=5)
        r.raise_for_status()
        return "num_ctx" in (r.json().get("parameters") or "")
    except Exception:
        return None
