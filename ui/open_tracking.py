"""Opens of the newsletters, read from Cloudflare Workers KV (optional: CF_ACCOUNT_ID, CF_KV_NAMESPACE_ID, CF_API_TOKEN)."""
import datetime
from concurrent.futures import ThreadPoolExecutor
import httpx
import net
import settings_store


def _configured() -> bool:
    return bool(settings_store.get("CF_API_TOKEN") and settings_store.get("CF_KV_NAMESPACE_ID"))


def _base() -> tuple:
    return (f"https://api.cloudflare.com/client/v4/accounts/{settings_store.get('CF_ACCOUNT_ID')}"
            f"/storage/kv/namespaces/{settings_store.get('CF_KV_NAMESPACE_ID')}",
            {"Authorization": f"Bearer {settings_store.get('CF_API_TOKEN')}"})


def _entries(base: str, headers: dict, key: str):
    """Opens stored under a key ("<user>:<date>"): [] when there are none, None when Cloudflare does not answer."""
    try:
        r = httpx.get(f"{base}/values/{key}", headers=headers, timeout=3)
        if r.status_code == 404:
            return []
        return (r.json() or []) if r.status_code == 200 else None
    except (httpx.HTTPError, ValueError):
        return None


def _at(entry: dict) -> str:
    return entry["opened_at"][:16].replace("T", " ")


def all_opens(days: int = 30):
    """{user: {date: {count, first, times}}} of the last N days; {} when the tracking is not set up; None when
    Cloudflare cannot be read."""
    if not _configured():
        return {}
    base, headers = _base()
    today = datetime.date.today()
    dates = {(today - datetime.timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days)}

    def names():
        try:
            r = httpx.get(f"{base}/keys", headers=headers, timeout=5)
            r.raise_for_status()
            return [k["name"] for k in r.json().get("result") or []]
        except (httpx.HTTPError, ValueError, AttributeError, KeyError, TypeError):
            return None

    keys = net.within(names, seconds=5)
    if keys is None:
        return None
    relevant = [k for k in keys if ":" in k and k.split(":", 1)[1] in dates]
    data: dict = {}
    if not relevant:
        return data
    with ThreadPoolExecutor(max_workers=8) as ex:
        for key, entries in zip(relevant, ex.map(lambda k: _entries(base, headers, k), relevant)):
            if entries:
                username, date = key.split(":", 1)
                times = [_at(e) + " UTC" for e in entries]
                data.setdefault(username, {})[date] = {"count": len(entries), "first": times[0], "times": times}
    return data


def user_opens(username: str, days: int = 7):
    """{date: {count, first}} of one subscriber; {} when the tracking is not set up; None when Cloudflare cannot be read."""
    if not _configured():
        return {}
    base, headers = _base()
    today = datetime.date.today()
    dates = [(today - datetime.timedelta(days=i)).strftime("%Y-%m-%d") for i in range(days)]

    def read():
        with ThreadPoolExecutor(max_workers=len(dates)) as ex:
            return list(ex.map(lambda d: _entries(base, headers, f"{username}:{d}"), dates))

    answers = net.within(read)
    if answers is None or all(a is None for a in answers):
        return None
    return {d: {"count": len(a), "first": _at(a[0])} for d, a in zip(dates, answers) if a}
