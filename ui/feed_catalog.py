"""Feed catalogue (issue #8): two lists of sources, never mixed.

- "mosaic": feeds.catalog.json, shipped with Mosaic, with a name and a language for each source;
- "kagi": the open catalogue of Kagi News (kite_feeds.json, MIT licence), addresses only. It is downloaded when the
  catalogue page is opened, at most once a day, and kept in cache/feed-catalog.json; the last copy is used when it
  cannot be read.

The Kagi list is written by other people: only its web addresses are kept, never one of a local network, and the
pages show its texts escaped. Nothing about the install is sent; GitHub sees the IP address, as for any download.
"""
import datetime
import ipaddress
import json
import os
import re
import time
import unicodedata
from pathlib import Path
from urllib.parse import urlparse

import httpx

import config
import net
import storage

# FEED_CATALOG_URL replaces the address (tests, forks)
DEFAULT_URL = "https://raw.githubusercontent.com/kagisearch/kite-public/main/kite_feeds.json"
KAGI_PAGE = "https://github.com/kagisearch/kite-public/blob/main/kite_feeds.json"
REFRESH_SECONDS = 24 * 3600
MAX_BYTES = 10 * 1024 * 1024   # 0.8 MB at the end of 2026
CHECK_BATCH = 12               # feeds read by one request of the page
SOURCES = ("mosaic", "kagi")
# Sites that republish articles of others
AGGREGATORS = ("news.google.com", "reddit.com")
# Kagi calls almost every country a "topic": the page sets these names apart, with the "region" and "city" entries.
# A place missing here is only shown among the topics.
PLACES = frozenset(" ".join(p.split()) for p in """
Afghanistan, Albania, Algeria, Andorra, Angola, Antigua and Barbuda, Argentina, Armenia, Australia, Austria, Azerbaijan, Bahamas,
Bahrain, Bangladesh, Barbados, Belarus, Belgium, Belize, Benin, Bhutan, Bolivia, Bosnia and Herzegovina, Botswana, Brazil, Brunei, Bulgaria,
Burkina Faso, Burundi, Cambodia, Cameroon, Canada, Cape Verde, Central African Republic, Chad, Chile, China, Colombia, Comoros, Congo,
Costa Rica, Croatia, Cuba, Cyprus, Czech Republic, Czechia, DR Congo, Denmark, Djibouti, Dominica, Dominican Republic, Ecuador, Egypt,
El Salvador, Equatorial Guinea, Eritrea, Estonia, Eswatini, Ethiopia, Fiji, Finland, France, Gabon, Gambia, Georgia, Germany, Ghana, Greece,
Greenland, Grenada, Guatemala, Guinea, Guinea-Bissau, Guyana, Haiti, Honduras, Hong Kong, Hungary, Iceland, India, Indonesia, Iran, Iraq,
Ireland, Israel, Italy, Ivory Coast, Jamaica, Japan, Jordan, Kazakhstan, Kenya, Kiribati, Kosovo, Kuwait, Kyrgyzstan, Laos, Latvia, Lebanon,
Lesotho, Liberia, Libya, Liechtenstein, Lithuania, Luxembourg, Macau, Madagascar, Malawi, Malaysia, Maldives, Mali, Malta, Marshall Islands,
Mauritania, Mauritius, Mexico, Micronesia, Moldova, Monaco, Mongolia, Montenegro, Morocco, Mozambique, Myanmar, Namibia, Nauru, Nepal,
Netherlands, New Zealand, Nicaragua, Niger, Nigeria, North Korea, North Macedonia, Norway, Oman, Pakistan, Palau, Palestine, Panama,
Papua New Guinea, Paraguay, Peru, Philippines, Poland, Portugal, Puerto Rico, Qatar, Romania, Russia, Rwanda, Samoa, San Marino, Saudi Arabia,
Senegal, Serbia, Seychelles, Sierra Leone, Singapore, Slovakia, Slovenia, Solomon Islands, Somalia, South Africa, South Korea, South Sudan,
Spain, Sri Lanka, Sudan, Suriname, Sweden, Switzerland, Syria, Taiwan, Tajikistan, Tanzania, Thailand, Timor-Leste, Togo, Tonga,
Trinidad and Tobago, Tunisia, Turkey, Turkmenistan, Tuvalu, UK, USA, Uganda, Ukraine, United Arab Emirates, United Kingdom, United States,
Uruguay, Uzbekistan, Vanuatu, Vatican City, Venezuela, Vietnam, Yemen, Zambia, Zimbabwe,
Africa, Asia, Caribbean, Central America, Central and South America, Europe, Latin America, Middle East, North America, Oceania, South America,
Madeira Island, North Carolina
""".split(","))

_YT_VIDEO_RE = re.compile(r"(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|embed/|live/)|youtu\.be/)([A-Za-z0-9_-]{11})", re.I)
_TRACKING_RE = re.compile(r"(utm_[^=]*|fbclid|gclid|mc_cid|mc_eid|ref|ref_src|cmpid|xtor)(=|$)", re.I)


def normalized_url(url: str) -> str:
    """Address reduced to what identifies the source: same rules as ConvertTo-NormalizedUrl (lib/Mosaic.Feeds.ps1)."""
    u = (url or "").strip()
    if not u:
        return ""
    video = _YT_VIDEO_RE.search(u)
    if video:
        return f"youtube:{video.group(1)}"
    u, _, query = u.split("#", 1)[0].partition("?")
    kept = [p for p in query.split("&") if p and not _TRACKING_RE.match(p)]
    u = re.sub(r"^www\.", "", re.sub(r"^https?://", "", u, flags=re.I), flags=re.I)
    host, slash, path = u.partition("/")
    return host.lower() + (slash + path).rstrip("/") + ("?" + "&".join(kept) if kept else "")


def host_of(url: str) -> str:
    try:
        return (urlparse(url).hostname or "").removeprefix("www.")
    except ValueError:
        return ""


def is_aggregator(url: str) -> bool:
    host = host_of(url)
    return any(host == a or host.endswith("." + a) for a in AGGREGATORS)


def is_place(topic: dict) -> bool:
    """A country, a region or a city ("France", "Germany | Berlin", "Switzerland (FR)"), not a subject ("Healthcare | USA")."""
    name = re.sub(r"\s*\([^)]*\)$", "", topic["name"].split("|")[0].strip()).removeprefix("The ")
    return topic.get("kind") in ("region", "city") or name in PLACES


def sort_key(text: str) -> str:
    """Alphabetical order for a reader: "Énergie" with the E, capitals ignored."""
    return "".join(c for c in unicodedata.normalize("NFD", text) if not unicodedata.combining(c)).casefold()


def _url() -> str:
    return os.environ.get("FEED_CATALOG_URL", "").strip() or DEFAULT_URL


def _is_public_web_address(url: str) -> bool:
    """An http(s) address of a public site: a list written by others must not make this server call the local network.
    The host the list itself comes from is accepted (a list served locally)."""
    if len(url) > 2000 or re.search(r"\s", url) or not re.match(r"https?://", url, re.I):
        return False
    host = host_of(url)
    if not host or host == host_of(_url()):
        return bool(host)
    try:
        return ipaddress.ip_address(host).is_global
    except ValueError:
        return "." in host and not re.fullmatch(r"[0-9.x]+", host) and not host.endswith((".local", ".localhost", ".internal", ".lan", ".home.arpa"))


def _clean(text, limit: int) -> str:
    return " ".join(str(text or "").split())[:limit]


def _read_kagi(raw) -> list[dict]:
    """Topics of the Kagi file, the entries of another shape left out. ValueError when nothing is usable."""
    topics = []
    for name, entry in raw.items() if isinstance(raw, dict) else []:
        if not isinstance(entry, dict) or not isinstance(entry.get("feeds"), list):
            continue
        # A space in an address (some are written so) is valid once encoded
        urls = (u.strip().replace(" ", "%20") for u in entry["feeds"] if isinstance(u, str))
        feeds = [{"url": u} for u in dict.fromkeys(u for u in urls if _is_public_web_address(u))]
        if not feeds:
            continue
        names = entry.get("display_names") if isinstance(entry.get("display_names"), dict) else {}
        topics.append({
            "name": _clean(name, 120),
            "labels": {str(k): _clean(v, 120) for k, v in names.items() if k in config.LANGUAGES and k != "en" and isinstance(v, str) and v.strip()},
            "language": _clean(entry.get("source_language"), 10).lower(),
            "kind": _clean(entry.get("category_type"), 20),
            "feeds": feeds,
        })
    if not topics:
        raise ValueError("no topic with feeds in the file")
    return topics


def _cache_file() -> Path:
    return config.DATA_DIR / "cache" / "feed-catalog.json"


def _read_cache() -> dict | None:
    try:
        data = json.loads(_cache_file().read_text(encoding="utf-8"))
        if isinstance(data["topics"], list) and all(isinstance(t["feeds"], list) and t["name"] for t in data["topics"]):
            return {"topics": data["topics"], "fetched_at": int(data["fetched_at"])}
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def _download() -> dict:
    content = b""
    with httpx.stream("GET", _url(), timeout=net.CLICK_TIMEOUT, follow_redirects=True, headers={"User-Agent": "mosaic-digest"}) as r:
        r.raise_for_status()
        for chunk in r.iter_bytes():
            content += chunk
            if len(content) > MAX_BYTES:
                raise ValueError(f"file larger than {MAX_BYTES} bytes")
    return {"fetched_at": int(time.time()), "topics": _read_kagi(json.loads(content))}


def _refresh() -> dict | None:
    """Downloads the Kagi list and keeps it; None (and a line in the log) when it cannot be read."""
    try:
        data = _download()
    except (httpx.HTTPError, OSError, ValueError) as e:
        storage._log(f"Kagi News feed catalogue not read: {str(e)[:200]}", "WARN")
        return None
    try:
        _cache_file().parent.mkdir(parents=True, exist_ok=True)
        storage.write_json_atomic(_cache_file(), data)
    except OSError as e:
        storage._log(f"Kagi News feed catalogue not kept: {e}", "WARN")
    return data


def kagi(refresh: bool = True) -> dict:
    """{"topics", "date" ("" = never read), "stale" (the last copy, the download failed)}. Waits for the download
    PAGE_SECONDS at most; a slower one goes on and is used by the next page."""
    cached = _read_cache()
    due = refresh and (not cached or not 0 <= time.time() - cached["fetched_at"] < REFRESH_SECONDS)
    fresh = net.within(_refresh) if due else None
    data = fresh or cached or {"topics": [], "fetched_at": 0}
    date = f"{datetime.datetime.fromtimestamp(data['fetched_at']):%Y-%m-%d}" if data["fetched_at"] else ""
    return {"topics": data["topics"], "date": date, "stale": bool(due and not fresh and cached)}


def mosaic() -> list[dict]:
    try:
        return storage.read_json(config.DATA_DIR / "feeds.catalog.json").get("categories", [])
    except FileNotFoundError:
        return []


def find_topic(source: str, name: str, refresh: bool = False) -> dict | None:
    topics = mosaic() if source == "mosaic" else kagi(refresh)["topics"] if source == "kagi" else []
    return next((t for t in topics if t["name"] == name), None)


def names_of(topic: dict) -> dict:
    """{language: name} of a topic: its own name is the English one."""
    return {"en": topic["name"], **(topic.get("labels") or {})}


def present_urls(feeds_data: dict) -> dict:
    """{normalized address: category} of the feeds already in feeds.json."""
    return {normalized_url(f.get("url", "")): c["name"] for c in feeds_data.get("categories", []) for f in c.get("feeds", [])}


def add_to(feeds_data: dict, source: str, topic: dict, category: str, chosen: list[dict]) -> tuple[int, int]:
    """Adds the chosen sources ({"url", "name", "language"}) to a category of feeds_data, created when it does not
    exist. Returns (added, already present); without anything to add, feeds_data is not changed."""
    known = {f["url"]: f for f in topic["feeds"]}
    present = present_urls(feeds_data)
    new, skipped = [], 0
    for c in chosen:
        key = normalized_url(c["url"])
        if key in present:
            skipped += 1
            continue
        present[key] = category
        own = known[c["url"]]
        feed = {"name": _clean(own.get("name") or c.get("name"), 200) or host_of(c["url"]), "url": c["url"]}
        language = own.get("language") or c.get("language")
        if language:
            feed["language"] = language
        new.append({**feed, "origin": source})
    if new:
        cat = next((c for c in feeds_data["categories"] if c["name"] == category), None)
        if cat is None:
            cat = {"name": category, "emoji": topic.get("emoji", "📁"), "feeds": []}
            names = names_of(topic)
            if category in names.values():
                # Named in the language of the interface: the newsletters of the other languages keep their own name
                labels = {code: name for code, name in names.items() if name != category}
                cat.update({k: v for k, v in (("labels", labels), ("color", topic.get("color"))) if v})
            feeds_data["categories"].append(cat)
        cat.setdefault("feeds", []).extend(new)
    return len(new), skipped
