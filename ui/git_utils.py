"""GIT_AUTOCOMMIT: commits the files the interface changes, in the git repository of the Mosaic folder (issue #17).

Only files that git versions are committed: a path the repository ignores (feeds.json and users/ in the
default .gitignore, personal data) is never forced in. A real git failure is logged and shown in the
interface until the next commit that works; with GIT_AUTOCOMMIT off nothing happens and nothing is shown."""
import datetime
import os
import re
import subprocess
import threading
from pathlib import Path
from typing import List, Optional

from config import GIT_DIR
import settings_store

_state_lock = threading.Lock()
_last_error: Optional[dict] = None   # {"at": "YYYY-MM-DD HH:MM", "message": "..."} of the last failure


class GitError(Exception):
    pass


def _log(message: str) -> None:
    """One line in the shared log (MOSAIC_LOG_FILE), the format of the generator."""
    line = f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} [WARN] [GIT] {message}"
    print(line, flush=True)
    try:
        log_file = Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log"))
        with log_file.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def _clean(text: str) -> str:
    """The useful line of a git error: the first "fatal:" or "error:" line (git ends some errors with a generic
    hint), else the last non-empty line; credentials of a URL masked, 300 characters at most."""
    lines = [l.strip() for l in (text or "").splitlines() if l.strip()]
    errors = [l for l in lines if l.startswith(("fatal:", "error:"))]
    msg = errors[0] if errors else (lines[-1] if lines else "unknown error")
    msg = re.sub(r"(\w+://)[^/@\s]+@", r"\1***@", msg)
    return msg[:300]


def _git(*args: str) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(["git", "-C", str(GIT_DIR), *args], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise GitError(str(e)) from e


def _check(p: subprocess.CompletedProcess) -> None:
    if p.returncode != 0:
        raise GitError(_clean(p.stderr or p.stdout))


def _is_ignored(path: str) -> bool:
    p = _git("check-ignore", "-q", "--", path)
    if p.returncode in (0, 1):
        return p.returncode == 0
    raise GitError(_clean(p.stderr))


def _set_error(message: Optional[str]) -> None:
    global _last_error
    with _state_lock:
        _last_error = None if message is None else {
            "at": f"{datetime.datetime.now():%Y-%m-%d %H:%M}", "message": message}


def commit(message: str, files: List[str]) -> str:
    """Commits the versioned files among `files`. Returns disabled, skipped (all ignored by git),
    unchanged (nothing to commit), committed or failed (logged, shown in the interface)."""
    if not settings_store.get_bool("GIT_AUTOCOMMIT"):
        return "disabled"
    try:
        tracked = [f for f in files if not _is_ignored(f)]
        if not tracked:
            return "skipped"
        _check(_git("add", "-A", "--", *tracked))
        if _git("diff", "--cached", "--quiet", "--", *tracked).returncode == 0:
            _set_error(None)
            return "unchanged"
        _check(_git("commit", "-q", "-m", message, "--", *tracked))
    except GitError as e:
        _set_error(str(e))
        _log(f"GIT_AUTOCOMMIT: commit failed ({', '.join(files)}): {e}")
        return "failed"
    _set_error(None)
    return "committed"


def last_error() -> Optional[dict]:
    """The last failure, only while GIT_AUTOCOMMIT is on (for the interface banner)."""
    if not settings_store.get_bool("GIT_AUTOCOMMIT"):
        return None
    with _state_lock:
        return dict(_last_error) if _last_error else None
