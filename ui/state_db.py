"""State data of Mosaic in one SQLite database (issue #22).

The *configuration* stays in files that administrators edit and version (.env, feeds.json, users/<n>/profile.json,
prompts/). The *state* the interface and the worker change all the time lives here, in transactions:

    seen              articles sent to a subscriber (7-day de-duplication memory)  — was users/<n>/seen_articles.json
    delivery          delivery status of each newsletter                           — was archives/<n>/delivery.json
    digest_cache      articles of the week for the Sunday digest                   — was users/<n>/weekly_digest_cache.json
    kv                small documents: the scheduler queue ("scheduler.queue")    — was queue.json
                      sign-in sessions of the interface ("ui.sessions", ui/sessions.py)
    scoring_outcome   latest scoring outcome of each subscriber (issue #28)
    scoring_history   score of every item of every newsletter
    newsletter_runs   one record per newsletter generated (issue #29)

Where: MOSAIC_DB, else <Mosaic folder>/state/mosaic.db. WAL mode: the interface reads while the worker writes.

Access: Python standard library only. The interface imports this module; the PowerShell worker runs it as a
command (``python3 ui/state_db.py --root <folder> <command>``, JSON in on stdin, JSON out on stdout), through
lib/Mosaic.State.ps1. One data layer, one schema, one migration code for both sides.

Old JSON files are imported the first time their data is asked for (or by ``import-all``), then renamed
``<name>.json.migrated`` (kept for one version). A damaged file is set aside as ``<name>.corrupt-<time>`` and
reported, never read as empty and never written over (as issue #15 did for the files).

Compatible with Python 3.7 (the system Python of some test machines), SQLite 3.22 and later.
"""
from __future__ import annotations

import argparse
import datetime
import itertools
import json
import os
import sqlite3
import sys
import time
from pathlib import Path

SCHEMA_VERSION = 2
DEFAULT_SEEN_DAYS = 7

# Each step brings the schema from version N-1 to N. Never change a published step: add one.
MIGRATIONS = {
    1: [
        """CREATE TABLE seen (
               user TEXT NOT NULL, url TEXT NOT NULL, date TEXT NOT NULL,
               PRIMARY KEY (user, url))""",
        "CREATE INDEX seen_user_date ON seen (user, date)",
        """CREATE TABLE delivery (
               folder TEXT NOT NULL, key TEXT NOT NULL, status TEXT NOT NULL, updated TEXT NOT NULL,
               PRIMARY KEY (folder, key))""",
        """CREATE TABLE digest_cache (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               user TEXT NOT NULL, year INTEGER NOT NULL, week INTEGER NOT NULL, url TEXT NOT NULL,
               entry TEXT NOT NULL,
               UNIQUE (user, year, week, url))""",
        "CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated TEXT NOT NULL)",
        """CREATE TABLE scoring_outcome (
               user TEXT NOT NULL, variant TEXT NOT NULL, date TEXT NOT NULL, status TEXT NOT NULL,
               scored INTEGER NOT NULL, expected INTEGER NOT NULL, reason TEXT NOT NULL,
               PRIMARY KEY (user, variant))""",
        """CREATE TABLE scoring_history (
               user TEXT NOT NULL, run TEXT NOT NULL, variant TEXT NOT NULL, url TEXT NOT NULL,
               category TEXT NOT NULL, kind TEXT NOT NULL, score INTEGER)""",
        "CREATE INDEX scoring_history_user_run ON scoring_history (user, run)",
    ],
    2: [
        # One record per newsletter generated and per variant (issue #29): counts, times, models, never names
        """CREATE TABLE newsletter_runs (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               user TEXT NOT NULL, date TEXT NOT NULL, variant TEXT NOT NULL,
               started TEXT NOT NULL, finished TEXT, result TEXT NOT NULL,
               record TEXT NOT NULL)""",
        "CREATE INDEX newsletter_runs_started ON newsletter_runs (started)",
        "CREATE INDEX newsletter_runs_user ON newsletter_runs (user, started)",
    ],
}


# ─── Connection ──────────────────────────────────────────────────────────────

def db_path(root) -> Path:
    env = os.environ.get("MOSAIC_DB", "").strip()
    return Path(env) if env else Path(root) / "state" / "mosaic.db"


def connect(root) -> sqlite3.Connection:
    """Opens the database (created when missing) and brings its schema up to date."""
    path = db_path(root)
    path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(path), timeout=30, isolation_level=None)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA busy_timeout = 30000")
    try:
        # Switching to WAL (once, when the file is new) and creating the schema need the lock of the whole
        # file, and SQLite may answer "locked" at once instead of waiting while another process opens it
        _retry_locked(lambda: _set_wal(conn))
        conn.execute("PRAGMA synchronous = NORMAL")
        _retry_locked(lambda: _migrate(conn))
    except Exception:
        conn.close()
        raise
    try:
        os.chmod(str(path), 0o600)
    except OSError:
        pass
    return conn


def _set_wal(conn) -> None:
    if conn.execute("PRAGMA journal_mode").fetchone()[0].lower() != "wal":
        conn.execute("PRAGMA journal_mode = WAL")


def _retry_locked(action, seconds: float = 30.0):
    """Runs action again while SQLite answers "database is locked" / "busy", for `seconds` at most."""
    deadline = time.monotonic() + seconds
    delay = 0.02
    while True:
        try:
            return action()
        except sqlite3.OperationalError as exc:
            text = str(exc).lower()
            if ("locked" not in text and "busy" not in text) or time.monotonic() > deadline:
                raise
            time.sleep(delay)
            delay = min(delay * 2, 0.5)


class _Tx:
    """BEGIN IMMEDIATE … COMMIT: one writer at a time, readers never blocked (WAL)."""

    def __init__(self, conn):
        self.conn = conn

    def __enter__(self):
        _retry_locked(lambda: self.conn.execute("BEGIN IMMEDIATE"))
        return self.conn

    def __exit__(self, kind, value, tb):
        self.conn.execute("ROLLBACK" if kind else "COMMIT")
        return False


def _migrate(conn) -> None:
    with _Tx(conn):
        conn.execute("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)")
        row = conn.execute("SELECT MAX(version) AS v FROM schema_version").fetchone()
        current = row["v"] or 0
        if current > SCHEMA_VERSION:
            raise RuntimeError("database schema %s is newer than this Mosaic (%s): update Mosaic" % (current, SCHEMA_VERSION))
        for version in range(current + 1, SCHEMA_VERSION + 1):
            for statement in MIGRATIONS[version]:
                conn.execute(statement)
            conn.execute("INSERT INTO schema_version (version) VALUES (?)", (version,))


def schema_version(conn) -> int:
    return conn.execute("SELECT MAX(version) AS v FROM schema_version").fetchone()["v"] or 0


def _now() -> str:
    return datetime.datetime.now().replace(microsecond=0).isoformat()


# ─── Old JSON files ──────────────────────────────────────────────────────────

PROBLEMS = []   # damaged old files met during this call, reported to the caller (log at ERROR)


def _read_legacy(path: Path):
    """Content of an old JSON file, or None when it is missing. A damaged one is set aside and reported."""
    if not path or not path.exists():
        return None
    try:
        raw = path.read_text(encoding="utf-8-sig")
        if not raw.strip():
            raise ValueError("empty file")
        return json.loads(raw)
    except (OSError, ValueError) as exc:
        aside = path.with_name("%s.corrupt-%s" % (path.name, time.strftime("%Y%m%d-%H%M%S")))
        try:
            path.rename(aside)
            PROBLEMS.append("Damaged file %s (%s): kept as %s, not imported" % (path, exc, aside.name))
        except OSError as exc2:
            PROBLEMS.append("Damaged file %s (%s), and it could not be set aside: %s" % (path, exc, exc2))
        return None


def _retire(path: Path) -> None:
    """An imported file is kept as <name>.migrated for one version, then the next major version removes it."""
    try:
        path.replace(path.with_name(path.name + ".migrated"))
    except OSError as exc:
        PROBLEMS.append("Imported file %s could not be renamed: %s" % (path, exc))


def _import_seen(conn, user: str, legacy) -> None:
    path = Path(legacy) if legacy else None
    data = _read_legacy(path)
    if data is None:
        return
    with _Tx(conn):
        for e in data if isinstance(data, list) else []:
            if isinstance(e, dict) and e.get("url") and e.get("date"):
                conn.execute("INSERT OR REPLACE INTO seen (user, url, date) VALUES (?, ?, ?)",
                             (user, str(e["url"]), str(e["date"])[:10]))
    _retire(path)


def _import_delivery(conn, folder: str, legacy) -> None:
    path = Path(legacy) if legacy else None
    data = _read_legacy(path)
    if data is None:
        return
    with _Tx(conn):
        for key, status in (data.items() if isinstance(data, dict) else []):
            conn.execute("INSERT OR IGNORE INTO delivery (folder, key, status, updated) VALUES (?, ?, ?, ?)",
                         (folder, str(key), str(status), _now()))
    _retire(path)


def _import_digest(conn, user: str, legacy) -> None:
    path = Path(legacy) if legacy else None
    data = _read_legacy(path)
    if data is None:
        return
    if isinstance(data, dict) and data.get("week") and data.get("year"):
        _digest_insert(conn, user, int(data["year"]), int(data["week"]), data.get("articles") or [], replace_week=False)
    _retire(path)


def _import_queue(conn, legacy) -> None:
    path = Path(legacy) if legacy else None
    data = _read_legacy(path)
    if data is None:
        return
    if isinstance(data, dict):
        with _Tx(conn):
            if conn.execute("SELECT 1 FROM kv WHERE key = 'scheduler.queue'").fetchone() is None:
                conn.execute("INSERT INTO kv (key, value, updated) VALUES ('scheduler.queue', ?, ?)",
                             (json.dumps(data, ensure_ascii=False), _now()))
    _retire(path)


def import_all(conn, root) -> dict:
    """Imports every old state file of a Mosaic folder (worker and interface start)."""
    root = Path(root)
    done = 0
    users = root / "users"
    for d in sorted(users.iterdir()) if users.is_dir() else []:
        if d.is_dir() and not d.is_symlink():
            for name, fn in (("seen_articles.json", _import_seen), ("weekly_digest_cache.json", _import_digest)):
                if (d / name).exists():
                    fn(conn, d.name, d / name)
                    done += 1
    archives = root / "archives"
    for d in sorted(archives.iterdir()) if archives.is_dir() else []:
        if d.is_dir() and not d.is_symlink() and (d / "delivery.json").exists():
            _import_delivery(conn, d.name, d / "delivery.json")
            done += 1
    if (root / "queue.json").exists():
        _import_queue(conn, root / "queue.json")
        done += 1
    return {"imported": done}


# ─── Articles sent (seen) ────────────────────────────────────────────────────

def _seen_cutoff(days: int) -> str:
    # Same window as before: an entry dated more than `days` days ago is forgotten (today counts)
    return (datetime.date.today() - datetime.timedelta(days=days)).isoformat()


def seen_urls(conn, user: str, days: int = DEFAULT_SEEN_DAYS, legacy=None) -> list:
    _import_seen(conn, user, legacy)
    rows = conn.execute("SELECT url FROM seen WHERE user = ? AND date > ? ORDER BY url", (user, _seen_cutoff(days)))
    return [r["url"] for r in rows]


def seen_add(conn, user: str, urls, date: str = "", days: int = DEFAULT_SEEN_DAYS, legacy=None) -> int:
    _import_seen(conn, user, legacy)
    date = date or datetime.date.today().isoformat()
    with _Tx(conn):
        for url in urls or []:
            if url:
                conn.execute("INSERT OR REPLACE INTO seen (user, url, date) VALUES (?, ?, ?)", (user, str(url), date))
        conn.execute("DELETE FROM seen WHERE user = ? AND date <= ?", (user, _seen_cutoff(days)))
    return conn.execute("SELECT COUNT(*) AS n FROM seen WHERE user = ?", (user,)).fetchone()["n"]


def seen_counts(conn, user: str, legacy=None) -> dict:
    _import_seen(conn, user, legacy)
    today = datetime.date.today().isoformat()
    total = conn.execute("SELECT COUNT(*) AS n FROM seen WHERE user = ?", (user,)).fetchone()["n"]
    day = conn.execute("SELECT COUNT(*) AS n FROM seen WHERE user = ? AND date = ?", (user, today)).fetchone()["n"]
    return {"total": total, "today": day}


def seen_clear_day(conn, user: str, date: str = "", legacy=None) -> dict:
    _import_seen(conn, user, legacy)
    date = date or datetime.date.today().isoformat()
    with _Tx(conn):
        cleared = conn.execute("DELETE FROM seen WHERE user = ? AND date = ?", (user, date)).rowcount
    remaining = conn.execute("SELECT COUNT(*) AS n FROM seen WHERE user = ?", (user,)).fetchone()["n"]
    return {"cleared": cleared, "remaining": remaining}


# ─── Delivery status ─────────────────────────────────────────────────────────

def delivery_set(conn, folder: str, key: str, status: str, legacy=None) -> None:
    _import_delivery(conn, folder, legacy)
    with _Tx(conn):
        conn.execute("INSERT OR REPLACE INTO delivery (folder, key, status, updated) VALUES (?, ?, ?, ?)",
                     (folder, key, status, _now()))


def delivery_get(conn, folder: str, legacy=None) -> dict:
    _import_delivery(conn, folder, legacy)
    rows = conn.execute("SELECT key, status FROM delivery WHERE folder = ? ORDER BY key", (folder,))
    return {r["key"]: r["status"] for r in rows}


def delivery_all(conn) -> list:
    rows = conn.execute("SELECT folder, key, status FROM delivery ORDER BY folder, key")
    return [dict(r) for r in rows]


# ─── Weekly digest cache ─────────────────────────────────────────────────────

def _digest_insert(conn, user, year, week, entries, replace_week=True) -> int:
    added = 0
    with _Tx(conn):
        if replace_week:
            # A new week starts a new cache, as the file did (the Sunday digest archived the previous one)
            conn.execute("DELETE FROM digest_cache WHERE user = ? AND NOT (year = ? AND week = ?)", (user, year, week))
        for e in entries:
            if not isinstance(e, dict) or not e.get("url"):
                continue
            cur = conn.execute("INSERT OR IGNORE INTO digest_cache (user, year, week, url, entry) VALUES (?, ?, ?, ?, ?)",
                               (user, year, week, str(e["url"]), json.dumps(e, ensure_ascii=False)))
            added += cur.rowcount
    return added


def digest_add(conn, user: str, year: int, week: int, entries, legacy=None) -> dict:
    _import_digest(conn, user, legacy)
    added = _digest_insert(conn, user, int(year), int(week), entries or [])
    total = conn.execute("SELECT COUNT(*) AS n FROM digest_cache WHERE user = ? AND year = ? AND week = ?",
                         (user, int(year), int(week))).fetchone()["n"]
    return {"added": added, "total": total}


def digest_get(conn, user: str, legacy=None):
    """The cache of the latest week of a subscriber, {week, year, articles}, or None."""
    _import_digest(conn, user, legacy)
    last = conn.execute("SELECT year, week FROM digest_cache WHERE user = ? ORDER BY year DESC, week DESC LIMIT 1",
                        (user,)).fetchone()
    if last is None:
        return None
    rows = conn.execute("SELECT entry FROM digest_cache WHERE user = ? AND year = ? AND week = ? ORDER BY id",
                        (user, last["year"], last["week"]))
    return {"week": last["week"], "year": last["year"], "articles": [json.loads(r["entry"]) for r in rows]}


def digest_clear(conn, user: str, year: int, week: int) -> int:
    with _Tx(conn):
        return conn.execute("DELETE FROM digest_cache WHERE user = ? AND year = ? AND week = ?",
                            (user, int(year), int(week))).rowcount


# ─── Scheduler queue ─────────────────────────────────────────────────────────

QUEUE_DEFAULT = {"queue": [], "running": None, "running_since": None}


def queue_get(conn, legacy=None) -> dict:
    _import_queue(conn, legacy)
    row = conn.execute("SELECT value FROM kv WHERE key = 'scheduler.queue'").fetchone()
    if row is None:
        return dict(QUEUE_DEFAULT)
    try:
        data = json.loads(row["value"])
    except ValueError:
        return dict(QUEUE_DEFAULT)
    return data if isinstance(data, dict) else dict(QUEUE_DEFAULT)


def queue_set(conn, state: dict, legacy=None) -> None:
    _import_queue(conn, legacy)
    value = {"queue": list(state.get("queue") or []), "running": state.get("running"),
             "running_since": state.get("running_since")}
    if isinstance(state.get("scheduled"), dict):   # last delivery day queued for each subscriber
        value["scheduled"] = state["scheduled"]
    with _Tx(conn):
        conn.execute("INSERT OR REPLACE INTO kv (key, value, updated) VALUES ('scheduler.queue', ?, ?)",
                     (json.dumps(value, ensure_ascii=False), _now()))


# ─── Small values (kv) ───────────────────────────────────────────────────────

def kv_get(conn, key: str):
    row = conn.execute("SELECT value FROM kv WHERE key = ?", (key,)).fetchone()
    if row is None:
        return None
    try:
        return json.loads(row["value"])
    except ValueError:
        return None


def kv_update(conn, key: str, change):
    """Value of key replaced by change(value) in one transaction (value: None when there is none)."""
    with _Tx(conn):
        value = change(kv_get(conn, key))
        conn.execute("INSERT OR REPLACE INTO kv (key, value, updated) VALUES (?, ?, ?)",
                     (key, json.dumps(value, ensure_ascii=False), _now()))
    return value


def kv_set(conn, key: str, value) -> None:
    with _Tx(conn):
        conn.execute("INSERT OR REPLACE INTO kv (key, value, updated) VALUES (?, ?, ?)",
                     (key, json.dumps(value, ensure_ascii=False), _now()))


# ─── Scoring ─────────────────────────────────────────────────────────────────

def scoring_outcome_set(conn, user: str, date: str, results) -> None:
    with _Tx(conn):
        conn.execute("DELETE FROM scoring_outcome WHERE user = ?", (user,))
        for r in results or []:
            conn.execute("INSERT OR REPLACE INTO scoring_outcome (user, variant, date, status, scored, expected, reason) "
                         "VALUES (?, ?, ?, ?, ?, ?, ?)",
                         (user, str(r.get("variant") or "default"), date, str(r.get("status") or ""),
                          int(r.get("scored") or 0), int(r.get("expected") or 0), str(r.get("reason") or "")))


def scoring_outcomes(conn, since: str = "") -> list:
    rows = conn.execute("SELECT * FROM scoring_outcome WHERE date >= ? ORDER BY user, variant", (since,))
    return [dict(r) for r in rows]


def scoring_history_add(conn, user: str, run: str, variant: str, items, keep_days: int = 0) -> int:
    with _Tx(conn):
        for it in items or []:
            conn.execute("INSERT INTO scoring_history (user, run, variant, url, category, kind, score) VALUES (?, ?, ?, ?, ?, ?, ?)",
                         (user, run, variant or "default", str(it.get("url") or ""), str(it.get("category") or ""),
                          str(it.get("kind") or "article"), it.get("score")))
        if keep_days and keep_days > 0:
            cutoff = (datetime.date.today() - datetime.timedelta(days=keep_days)).isoformat()
            conn.execute("DELETE FROM scoring_history WHERE run < ?", (cutoff,))
    return len(items or [])


# ─── Newsletter runs (issue #29) ─────────────────────────────────────────────

def run_add(conn, record: dict, keep_days: int = 0) -> int:
    with _Tx(conn):
        cur = conn.execute("INSERT INTO newsletter_runs (user, date, variant, started, finished, result, record) "
                           "VALUES (?, ?, ?, ?, ?, ?, ?)",
                           (str(record.get("user") or ""), str(record.get("date") or ""),
                            str(record.get("variant") or "default"), str(record.get("started") or _now()),
                            record.get("finished"), str(record.get("result") or ""),
                            json.dumps(record, ensure_ascii=False)))
        if keep_days and keep_days > 0:
            cutoff = (datetime.date.today() - datetime.timedelta(days=keep_days)).isoformat()
            conn.execute("DELETE FROM newsletter_runs WHERE started < ?", (cutoff,))
        return cur.lastrowid


def runs_between(conn, start: str, end: str, user: str = "") -> list:
    """Records whose start is in [start, end) (ISO texts), oldest first."""
    sql = "SELECT record FROM newsletter_runs WHERE started >= ? AND started < ?"
    args = [start, end]
    if user:
        sql += " AND user = ?"
        args.append(user)
    rows = conn.execute(sql + " ORDER BY started, id", args)
    return [json.loads(r["record"]) for r in rows]


# Generations looked at for each subscriber. Replayed on real history: more of them avoid few more late newsletters
# and, once the model gets faster, send the next ones hours too early for as many days.
DURATION_RUNS = 2
DURATION_MAX_MINUTES = 180   # a run gone wrong never moves the next start by more than this


def _generations(conn, user: str):
    """Start, end and records of the last generations of a subscriber, latest first. Dry runs and newsletters without
    content are left out. One generation writes a record per variant; their times overlap (each start is moved back by
    the collection time), which is how they are put together."""
    rows = conn.execute("SELECT started, finished, record FROM newsletter_runs WHERE user = ? AND finished IS NOT NULL "
                        "AND result IN ('sent', 'archived', 'failed') ORDER BY started DESC, id DESC LIMIT 50", (user,))
    last = None
    for r in rows:
        try:
            start = datetime.datetime.strptime(r["started"][:19], "%Y-%m-%dT%H:%M:%S")
            end = datetime.datetime.strptime(r["finished"][:19], "%Y-%m-%dT%H:%M:%S")
        except ValueError:
            continue
        if last and end >= last[0]:
            last = (min(start, last[0]), max(end, last[1]), last[2] + [r["record"]])
            continue
        if last:
            yield last
        last = (start, end, [r["record"]])
    if last:
        yield last


def _run_users(conn) -> list:
    return [r["user"] for r in conn.execute("SELECT DISTINCT user FROM newsletter_runs")]


def run_durations(conn) -> dict:
    """{subscriber: minutes} — the longest of the last two generations of each subscriber, for the start time of the
    next one (scheduler) and the time shown by the interface."""
    out = {}
    for user in _run_users(conn):
        seconds = [(end - start).total_seconds() for start, end, _ in itertools.islice(_generations(conn, user), DURATION_RUNS)]
        if seconds:
            out[user] = int(min(DURATION_MAX_MINUTES, max(1, -(-max(seconds) // 60))))
    return out


# Generations behind the range shown while the feeds are chosen. Replayed on real history: fewer of them miss the
# real time more often, more of them change nothing. Below the minimum, no time is shown.
ESTIMATE_RUNS = 7
ESTIMATE_RUNS_MIN = 3


def _run_costs(conn, user: str):
    """(start, models, fixed seconds, seconds per feed) of the last generations of a subscriber, latest first: the
    scoring and the summaries grow with the feeds, the rest does not."""
    for start, end, records in _generations(conn, user):
        feeds, growing, models = 0, 0.0, set()
        for record in map(json.loads, records):
            sources, times = record.get("sources") or {}, record.get("times") or {}
            feeds = max(feeds, (sources.get("rss") or 0) + (sources.get("youtube") or 0))
            growing += (times.get("scoring") or 0) + (times.get("summaries") or 0)
            models.update((p.get("pass"), p.get("provider"), p.get("model"), p.get("mode"))
                          for p in record.get("llm") or [] if p.get("pass") in ("scoring", "summaries"))
        if feeds and growing:
            yield start, models, max(0, round((end - start).total_seconds() - growing)), round(growing / feeds, 1)


def run_costs(conn, user: str) -> list:
    """[[fixed seconds, seconds per feed], …] — what the last generations cost, for the time shown while the feeds of
    this subscriber are chosen. Only those made with the models of the last one; a short history is completed with the
    other subscribers. Empty when there is too little to tell."""
    own = list(itertools.islice(_run_costs(conn, user), ESTIMATE_RUNS))
    runs = [r for r in own if r[1] == own[0][1]]
    if len(runs) < ESTIMATE_RUNS_MIN:
        others = sorted((r for u in _run_users(conn) if u != user for r in itertools.islice(_run_costs(conn, u), ESTIMATE_RUNS)),
                        key=lambda r: r[0], reverse=True)
        models = (runs or others or [(None, None)])[0][1]
        runs = (runs + [r for r in others if r[1] == models])[:ESTIMATE_RUNS]
    return [[fixed, per_feed] for _, _, fixed, per_feed in runs] if len(runs) >= ESTIMATE_RUNS_MIN else []


# ─── Subscribers renamed or deleted (interface) ──────────────────────────────

def rename_user(conn, old: str, new: str) -> None:
    with _Tx(conn):
        for table, column in (("seen", "user"), ("digest_cache", "user"), ("scoring_outcome", "user"),
                              ("scoring_history", "user"), ("newsletter_runs", "user"), ("delivery", "folder")):
            conn.execute("UPDATE %s SET %s = ? WHERE %s = ?" % (table, column, column), (new, old))


def delete_user(conn, user: str) -> None:
    """Forgets the state of a deleted subscriber. Delivery statuses and run history stay, like the archives."""
    with _Tx(conn):
        for table in ("seen", "digest_cache", "scoring_outcome"):
            conn.execute("DELETE FROM %s WHERE user = ?" % table, (user,))


# ─── Backup ──────────────────────────────────────────────────────────────────

def backup(conn, dest) -> str:
    """Consistent copy of the database while Mosaic runs (SQLite online backup)."""
    dest = Path(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    target = sqlite3.connect(str(dest))
    try:
        conn.backup(target)
    finally:
        target.close()
    return str(dest)


# ─── Command line, for the PowerShell worker ─────────────────────────────────

def _run(command: str, root: str, args: dict):
    conn = connect(root)
    try:
        a = args
        if command == "seen-get":
            return seen_urls(conn, a["user"], int(a.get("days") or DEFAULT_SEEN_DAYS), a.get("legacy"))
        if command == "seen-add":
            return seen_add(conn, a["user"], a.get("urls") or [], a.get("date") or "", int(a.get("days") or DEFAULT_SEEN_DAYS), a.get("legacy"))
        if command == "seen-counts":
            return seen_counts(conn, a["user"], a.get("legacy"))
        if command == "delivery-set":
            return delivery_set(conn, a["folder"], a["key"], a["status"], a.get("legacy"))
        if command == "delivery-get":
            return delivery_get(conn, a["folder"], a.get("legacy"))
        if command == "digest-add":
            return digest_add(conn, a["user"], a["year"], a["week"], a.get("entries") or [], a.get("legacy"))
        if command == "digest-get":
            return digest_get(conn, a["user"], a.get("legacy"))
        if command == "digest-clear":
            return digest_clear(conn, a["user"], a["year"], a["week"])
        if command == "queue-get":
            return queue_get(conn, a.get("legacy"))
        if command == "queue-set":
            return queue_set(conn, a.get("state") or {}, a.get("legacy"))
        if command == "kv-get":
            return kv_get(conn, a["key"])
        if command == "kv-set":
            return kv_set(conn, a["key"], a.get("value"))
        if command == "scoring-outcome-set":
            return scoring_outcome_set(conn, a["user"], a["date"], a.get("results") or [])
        if command == "scoring-outcomes":
            return scoring_outcomes(conn, a.get("since") or "")
        if command == "scoring-history-add":
            return scoring_history_add(conn, a["user"], a["run"], a.get("variant") or "default", a.get("items") or [], int(a.get("keep_days") or 0))
        if command == "run-add":
            return run_add(conn, a.get("record") or {}, int(a.get("keep_days") or 0))
        if command == "runs-between":
            return runs_between(conn, a["start"], a["end"], a.get("user") or "")
        if command == "run-durations":
            return run_durations(conn)
        if command == "import-all":
            return import_all(conn, root)
        if command == "backup":
            return backup(conn, a["file"])
        if command == "schema-version":
            return schema_version(conn)
        raise ValueError("unknown command: %s" % command)
    finally:
        conn.close()


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="State database of Mosaic (issue #22)")
    parser.add_argument("--root", default=os.environ.get("MOSAIC_DIR") or os.getcwd(), help="Mosaic folder")
    parser.add_argument("command")
    parser.add_argument("file", nargs="?", help="backup: the file to write")
    ns = parser.parse_args(argv)
    raw = "" if sys.stdin is None or sys.stdin.isatty() else sys.stdin.read()
    args = json.loads(raw) if raw.strip() else {}
    if ns.file:
        args["file"] = ns.file
    try:
        result = _run(ns.command, ns.root, args)
    except Exception as exc:   # reported to the caller as JSON, which throws in PowerShell
        sys.stdout.write(json.dumps({"ok": False, "error": "%s: %s" % (type(exc).__name__, exc), "problems": PROBLEMS}))
        return 1
    # ASCII only: no encoding question between PowerShell and Python, whatever the locale of the container
    sys.stdout.write(json.dumps({"ok": True, "result": result, "problems": PROBLEMS}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
