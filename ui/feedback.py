"""Feedback (issue #13): the "Give feedback" form leads to a pre-filled GitHub issue.

Mosaic sends nothing itself: the browser opens the new issue page of the repository with the title and
the body in its address, and the administrator reads and edits everything on GitHub before submitting.
The details added to the body (version, LLM providers and models, Ollama on CPU or GPU) are shown on the
form first; readers, addresses, feeds and descriptions are never added.

The dashboard invites to give feedback once, three weeks after the first newsletter sent
(FEEDBACK_INVITE=done in .env when dismissed or when feedback was sent).
"""
import datetime
import json
import os
import platform
from pathlib import Path
from urllib.parse import urlencode

import httpx

import config
import settings_store

REPOSITORY = "apetitjean/mosaic-digest"
NEW_ISSUE_URL = f"https://github.com/{REPOSITORY}/issues/new"
INVITE_AFTER_DAYS = 21
FIELD_MAX = 1500            # characters kept per field: GitHub refuses addresses of more than ~8000 characters
KINDS = ("feedback", "bug")


def _ollama_hardware(base_url: str) -> str:
    """Where Ollama keeps the loaded model: GPU, CPU, or a split (from its /api/ps)."""
    try:
        models = httpx.get(f"{base_url}/api/ps", timeout=2).raise_for_status().json().get("models") or []
    except (httpx.HTTPError, ValueError, AttributeError):
        return "unknown"
    size = sum(int(m.get("size") or 0) for m in models)
    vram = sum(int(m.get("size_vram") or 0) for m in models)
    if not models or size <= 0:
        return "no model loaded"
    if vram <= 0:
        return "CPU"
    if vram >= size:
        return "GPU"
    gpu = round(100 * vram / size)
    return f"GPU {gpu} % / CPU {100 - gpu} %"


def details(models: dict, ollama_url: str) -> list[str]:
    """The lines added to the issue, as shown on the form."""
    def fast(key):
        return " (fast mode)" if settings_store.get(key, "").lower() == "false" else ""
    in_docker = Path("/.dockerenv").exists()
    lines = [
        f"Mosaic {config.APP_VERSION}",
        f"System: {platform.system()}{' (Docker)' if in_docker else ''}",
        f"Scoring: {models['DEFAULT_SCORING_PROVIDER']} / {models['OLLAMA_MODEL_SCORING']}{fast('OLLAMA_THINK_SCORING')}",
        f"Summaries: {models['DEFAULT_SUMMARIES_PROVIDER']} / {models['OLLAMA_MODEL_SUMMARIES']}{fast('OLLAMA_THINK_SUMMARIES')}",
    ]
    if "ollama" in (models["DEFAULT_SCORING_PROVIDER"], models["DEFAULT_SUMMARIES_PROVIDER"]):
        lines.append(f"Ollama hardware: {_ollama_hardware(ollama_url)}")
    return lines


def _clip(text: str) -> str:
    text = (text or "").replace("\r\n", "\n").strip()
    return text if len(text) <= FIELD_MAX else text[:FIELD_MAX].rstrip() + " […]"


def issue_url(kind: str, works: str, not_working: str, idea: str, detail_lines) -> str:
    """Address of the pre-filled new issue; "" when nothing was typed."""
    kind = kind if kind in KINDS else "feedback"
    works, not_working, idea = _clip(works), _clip(not_working), _clip(idea)
    if not (works or not_working or idea):
        return ""
    if kind == "bug":
        sections = [("What happened", not_working), ("What works well", works), ("Idea", idea)]
        first = not_working or idea or works
        prefix, label = "Bug", "bug"
    else:
        sections = [("What works well", works), ("What does not work", not_working), ("Idea", idea)]
        first = idea or not_working or works
        prefix, label = "Feedback", "feedback"
    title = f"{prefix}: {first.splitlines()[0][:70]}"
    body = "\n\n".join(f"### {h}\n\n{t}" for h, t in sections if t)
    if detail_lines:
        body += "\n\n### Details\n\n" + "\n".join(f"- {line}" for line in detail_lines)
    return NEW_ISSUE_URL + "?" + urlencode({"title": title, "body": body, "labels": label})


def usage() -> dict:
    """Newsletters sent so far and the date of the first one (delivery statuses of the state database, issue #22)."""
    import core
    import state_db
    sent, first = 0, None
    try:
        with core.state() as conn:
            archives = config.DATA_DIR / "archives"
            for d in sorted(archives.iterdir()) if archives.is_dir() else []:
                if (d / "delivery.json").is_file() and not d.is_symlink():
                    state_db.delivery_get(conn, d.name, d / "delivery.json")   # old file imported first
            rows = state_db.delivery_all(conn)
    except Exception:
        rows = []
    for row in rows:
        day, status = row["key"], row["status"]
        if status != "sent":
            continue
        sent += 1
        try:
            d = datetime.date.fromisoformat(day[:10])
        except ValueError:
            continue
        first = d if first is None or d < first else first
    return {"sent": sent, "first": first}


def invitation(today=None):
    """{"sent": N} once the first newsletter is three weeks old, until dismissed; else None."""
    if settings_store.get("FEEDBACK_INVITE", "") == "done":
        return None
    u = usage()
    today = today or datetime.date.today()
    if u["first"] is None or (today - u["first"]).days < INVITE_AFTER_DAYS:
        return None
    return {"sent": u["sent"]}


def close_invitation() -> None:
    settings_store.set_values({"FEEDBACK_INVITE": "done"})
