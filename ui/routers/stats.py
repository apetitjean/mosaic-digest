"""Statistics of the newsletters for the administrator (issue #29): the run history of the state database, filtered
by period and subscriber, with averages per model and per version, and a CSV export. Counts only: the history holds
no article, video, feed or channel name."""
import csv
import datetime
import io
import re
from typing import Optional
from fastapi import APIRouter, Depends, Request
from fastapi.responses import HTMLResponse, Response
import config
import state_db
from web import templates, verify
from core import list_users, state

router = APIRouter()

PERIODS = (7, 30, 90, 365, 0)   # days; 0 = everything


def _runs(days: int, user: str) -> list:
    end = (datetime.datetime.now() + datetime.timedelta(days=1)).isoformat(timespec="seconds")
    start = (datetime.datetime.now() - datetime.timedelta(days=days)).isoformat(timespec="seconds") if days else "0000"
    with state() as conn:
        return state_db.runs_between(conn, start, end, user)


def model_name(name: str) -> str:
    """Readable name of a model, without its size, context and quantization: "gemma4-e4b-9.6gb" gives "Gemma 4 E4B".
    Same rules as Get-ModelDisplayName in lib/Mosaic.RunHistory.ps1."""
    words = []
    for w in re.split(r"[-_:\s]+", re.sub(r"(?i)[-_:.](q\d\w*|fp16|bf16)$", "", (name or "").split("/")[-1])):
        if not w or re.fullmatch(r"(?i)\d+(\.\d+)?gb|\d+k|no-?think|think|it|latest|gguf", w):
            continue
        if w.lower() in ("gpt", "oss", "qat", "glm", "vl") or re.fullmatch(r"(?i)e?\d+(\.\d+)?[bm]|[a-z]\d+", w):
            words.append(w.upper())
        else:
            w = re.sub(r"(?i)^([a-z]{3,})(\d+(\.\d+)?)$", r"\1 \2", w)
            words.append(w[0].upper() + w[1:])
    return " ".join(words) or name


templates.env.filters["model_name"] = model_name


def _mean(values) -> Optional[float]:
    values = [v for v in values if v is not None]
    return round(sum(values) / len(values), 1) if values else None


def summarise(runs: list) -> dict:
    """Totals, averages per model (and pass) and per version. Pure: only the records."""
    done = [r for r in runs if r.get("result") != "skipped"]
    analysed = sum((r.get("items") or {}).get("articles_analysed", 0) + (r.get("items") or {}).get("videos_analysed", 0) for r in done)
    kept = sum((r.get("items") or {}).get("articles_kept", 0) + (r.get("items") or {}).get("videos_kept", 0) for r in done)
    totals = {
        "newsletters": len(done),
        "sent": sum(1 for r in done if r.get("result") in ("sent", "archived")),
        "failed": sum(1 for r in done if r.get("result") == "failed"),
        "total_time": _mean((r.get("times") or {}).get("total") for r in done),
        "delay": _mean(r.get("delay_minutes") for r in done),
        "kept_share": round(100 * kept / analysed, 1) if analysed else None,
        "feed_errors": _mean(r["sources"].get("rss_failed", 0) + r["sources"].get("youtube_failed", 0) for r in done if r.get("sources")),
    }
    models: dict = {}
    for r in done:
        items = (r.get("items") or {})
        n_items = items.get("articles_analysed", 0) + items.get("videos_analysed", 0)
        for llm in r.get("llm") or []:
            key = (llm.get("pass", ""), llm.get("model", ""), llm.get("mode", ""))
            m = models.setdefault(key, {"pass": key[0], "model": key[1], "mode": key[2], "provider": llm.get("provider", ""),
                                        "size": " · ".join(x for x in (llm.get("parameter_size"), llm.get("quantization")) if x),
                                        "gb": None, "runs": 0, "seconds": [], "per_item": [], "speed": [], "calls": 0, "failed": 0})
            m["runs"] += 1
            m["gb"] = llm.get("size_gb") or m["gb"]
            m["seconds"].append(llm.get("seconds"))
            if key[0] == "scoring" and n_items and llm.get("seconds") is not None:
                m["per_item"].append(llm["seconds"] / n_items)
            m["speed"].append(llm.get("tokens_per_second"))
            m["calls"] += llm.get("calls", 0)
            m["failed"] += llm.get("failed_calls", 0)
    model_rows = [dict(m, seconds=_mean(m["seconds"]), per_item=_mean(m["per_item"]), speed=_mean(m["speed"]))
                  for m in sorted(models.values(), key=lambda x: (x["pass"], x["model"], x["mode"]))]
    versions: dict = {}
    for r in done:
        versions.setdefault(r.get("version") or "?", []).append(r)
    version_rows = [{"version": v, "newsletters": len(rs),
                     "total_time": _mean((r.get("times") or {}).get("total") for r in rs),
                     "scoring_time": _mean((r.get("times") or {}).get("scoring") for r in rs)}
                    for v, rs in sorted(versions.items())]
    return {"totals": totals, "models": model_rows, "versions": version_rows, "speed": speed_by_day(done)}


def speed_by_day(runs: list) -> list:
    """Speed of each model and pass, day by day, newest first, with what can explain a change: threads, version of
    the server, context, reasoning, heat. One row per different set of these. Pure: only the records."""
    rows: dict = {}
    for r in runs:
        items = r.get("items") or {}
        n_items = items.get("articles_analysed", 0) + items.get("videos_analysed", 0)
        for llm in r.get("llm") or []:
            key = tuple(llm.get(k) or "" for k in ("pass", "model", "num_thread", "server_version", "context_loaded", "num_ctx", "mode"))
            d = rows.setdefault(((r.get("started") or "")[:10],) + key, {
                "date": (r.get("started") or "")[:10], "pass": key[0], "model": key[1], "threads": llm.get("num_thread"),
                "server": llm.get("server_version"), "context": llm.get("context_loaded") or llm.get("num_ctx"),
                "mode": llm.get("mode") or "", "gb": llm.get("size_gb"), "runs": 0, "out": 0, "gen": 0.0, "calls": 0, "plain": [], "per_item": [], "temp": [], "slow": []})
            d["runs"] += 1
            if llm.get("tokens_out") and llm.get("generation_seconds"):
                d["out"] += llm["tokens_out"]
                d["gen"] += llm["generation_seconds"]
                d["calls"] += llm.get("calls") or 0
            elif llm.get("tokens_per_second"):   # records written before the generation time was kept
                d["plain"].append(llm["tokens_per_second"])
            if key[0] == "scoring" and n_items and llm.get("seconds"):
                d["per_item"].append(llm["seconds"] / n_items)
            d["temp"].append(llm.get("cpu_temp_max"))
            d["slow"].append(llm.get("throttled_seconds"))
    out = []
    for _key, d in sorted(rows.items(), key=lambda kv: tuple(str(x) for x in kv[0]), reverse=True):
        temps = [t for t in d["temp"] if t is not None]
        slow = [s for s in d["slow"] if s is not None]
        out.append(dict(d, speed=round(d["out"] / d["gen"], 1) if d["gen"] else _mean(d["plain"]),
                        out_avg=round(d["out"] / d["calls"]) if d["calls"] else None,
                        per_item=_mean(d["per_item"]), temp=max(temps) if temps else None, slow=round(sum(slow)) if slow else None))
    return out


CSV_COLUMNS = [
    ("started", lambda r: r.get("started")), ("user", lambda r: r.get("user")), ("variant", lambda r: r.get("variant")),
    ("version", lambda r: r.get("version")), ("result", lambda r: r.get("result")), ("due", lambda r: r.get("due")),
    ("sent_at", lambda r: r.get("sent_at")), ("delay_minutes", lambda r: r.get("delay_minutes")),
] + [(f"{g}_{k}", (lambda g, k: lambda r: (r.get(g) or {}).get(k))(g, k)) for g, keys in (
    ("sources", ("rss", "rss_failed", "youtube", "youtube_failed")),
    ("items", ("articles_analysed", "articles_kept", "videos_analysed", "videos_kept", "summaries", "highlights")),
    ("quality", ("scoring_status", "scored", "expected")),
    ("size", ("html_kb", "text_chars")),
    ("times", ("collection", "scoring", "summaries", "highlights", "render", "sending", "total")),
) for k in keys] + [(f"{p}_{k}", (lambda p, k: lambda r: next((l.get(k) for l in r.get("llm") or [] if l.get("pass") == p), None))(p, k))
                    for p in ("scoring", "summaries", "highlights")
                    for k in ("provider", "server_version", "model", "base_model", "parameter_size", "quantization", "num_ctx",
                              "num_thread", "temperature", "mode", "calls", "failed_calls", "tokens_in", "tokens_out",
                              "tokens_per_second", "seconds", "size_gb", "digest", "modified", "num_thread_source", "reasoning_seen",
                              "tokens_out_avg", "load_seconds", "prompt_seconds", "generation_seconds", "prompt_tokens_per_second",
                              "memory_gb", "gpu_percent", "context_loaded", "cpu_temp_max", "throttled_seconds")
] + [(f"environment_{k}", (lambda k: lambda r: (r.get("environment") or {}).get(k))(k))
     for k in ("cpu", "cores", "cores_allowed", "cpu_mhz", "memory_gb", "memory_available_gb", "swap_free_gb", "load_1", "load_15",
               "kernel", "boot", "powershell")]


def _filters(days: int, user: str):
    days = days if days in PERIODS else 30
    names = sorted(u["_dirname"] for u in list_users())
    return days, (user if user in names else ""), names


@router.get("/stats", response_class=HTMLResponse)
def stats_page(request: Request, days: int = 30, user: str = "", _=Depends(verify)):
    days, user, names = _filters(days, user)
    runs = _runs(days, user)
    return templates.TemplateResponse(request, "stats.html", {
        "request": request, "version": config.APP_VERSION, "days": days, "user": user, "users": names,
        "periods": PERIODS, "runs": list(reversed(runs)), "summary": summarise(runs)})


@router.get("/stats.csv")
def stats_csv(days: int = 30, user: str = "", _=Depends(verify)):
    days, user, _names = _filters(days, user)
    out = io.StringIO()
    w = csv.writer(out)
    w.writerow([c for c, _f in CSV_COLUMNS])
    for r in _runs(days, user):
        w.writerow(["" if f(r) is None else f(r) for _c, f in CSV_COLUMNS])
    return Response(out.getvalue(), media_type="text/csv; charset=utf-8",
                    headers={"Content-Disposition": f'attachment; filename="mosaic-runs-{datetime.date.today().isoformat()}.csv"'})
