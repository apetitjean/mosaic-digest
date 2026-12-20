"""Logs and open tracking pages, and their APIs."""
import datetime
import httpx
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import HTMLResponse
import config
import settings_store
from web import templates, verify
from core import LOG_FILE, list_users

router = APIRouter()


@router.get("/api/logs/levels")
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


@router.get("/tracking", response_class=HTMLResponse)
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


@router.get("/api/tracking")
def api_tracking(days: int = 30, _=Depends(verify)):
    return _fetch_tracking_data(days)


@router.get("/logs", response_class=HTMLResponse)
def logs_page(request: Request, _=Depends(verify)):
    return templates.TemplateResponse(request, "logs.html", {"request": request, "version": config.APP_VERSION})


@router.get("/api/logs")
def api_logs(n: int = 200, level: str = "all", _=Depends(verify)):
    if level == "problems":
        return _read_problem_lines(n)
    return _read_log_lines(n)


@router.post("/api/logs/archive")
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
