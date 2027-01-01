"""Instance settings: the .env file at the root of the Mosaic folder, shared by the generator and the UI.

- Read at each use: a value changed here (UI, setup wizard or by hand) applies without a restart.
- A key that .env leaves empty or does not set falls back to the container environment
  (the old ui/.env file, still read by docker-compose.yml when it exists), then to the default.
- Writes keep the comments and the order of the file; a commented-out "# KEY=..." line is reused.
- Values are written as is (no quotes): the PowerShell scripts read KEY=value literally.

Admin password: stored hashed (UI_PASSWORD_HASH, PBKDF2-SHA256), or read from UI_PASSWORD_FILE (Docker secret:
a password or a hash). An old plain UI_PASSWORD still works. Without any, the first visitor creates the account
on /welcome, within FIRST_RUN_WINDOW_MINUTES (30) of the start.
"""
import hashlib
import os
import re
import secrets
import tempfile
import threading
import time
from pathlib import Path

import config

_lock = threading.Lock()
_KEY_RE = re.compile(r"^\s*(#\s*)?([A-Z][A-Z0-9_]*)\s*=(.*)$")
# Placeholder passwords of the examples: never accepted as a real password
PLACEHOLDER_PASSWORDS = {"", "changeme", "change_me", "password"}
PBKDF2_ITERATIONS = 310_000


def env_file() -> Path:
    return config.ENV_FILE


def read_all() -> dict:
    """Active KEY=value pairs of .env (commented lines ignored)."""
    values = {}
    f = env_file()
    if f.exists():
        for line in f.read_text(encoding="utf-8").splitlines():
            m = _KEY_RE.match(line)
            if m and not m.group(1):
                values[m.group(2)] = m.group(3).strip()
    return values


# Old (French) name of each renamed key (issue #19): read when the new one is not set, until Mosaic 2.0
_OLD_NAME = {new: old for old, new in config.RENAMED_ENV_KEYS.items()}


def get(key: str, default: str = "") -> str:
    values = read_all()
    v = values.get(key, "")
    if v == "":
        v = os.environ.get(key, "").strip()
    old = _OLD_NAME.get(key)
    if v == "" and old:
        v = values.get(old, "") or os.environ.get(old, "").strip()
    return v if v != "" else default


def old_names() -> list:
    """Old names still set in .env (the worker renames them at its next start)."""
    values = read_all()
    return [old for old in config.RENAMED_ENV_KEYS if old in values]


def get_bool(key: str, default: bool = False) -> bool:
    v = get(key, "")
    if v == "":
        return default
    return v.lower() in ("1", "true", "yes", "on")


def get_int(key: str, default: int = 0) -> int:
    try:
        return int(get(key, str(default)))
    except ValueError:
        return default


def is_set(key: str) -> bool:
    return get(key, "") != ""


def set_values(updates: dict) -> None:
    """Writes KEY=value lines in .env. None removes the key. Creates .env from .env.example if needed."""
    for k, v in updates.items():
        if not re.fullmatch(r"[A-Z][A-Z0-9_]*", k):
            raise ValueError(f"Invalid key {k}")
        if v is not None and ("\n" in str(v) or "\r" in str(v)):
            raise ValueError(f"Invalid value for {k}")
    with _lock:
        f = env_file()
        if not f.exists():
            example = f.parent / ".env.example"
            _write_private(f, example.read_text(encoding="utf-8") if example.exists() else "")
        lines = f.read_text(encoding="utf-8").splitlines()
        pending = dict(updates)
        # Writing a renamed key removes its old name (issue #19)
        for k in updates:
            if k in _OLD_NAME:
                pending.setdefault(_OLD_NAME[k], None)
        out = []
        # 1. active lines
        for line in lines:
            m = _KEY_RE.match(line)
            if m and not m.group(1) and m.group(2) in pending:
                v = pending.pop(m.group(2))
                if v is not None:
                    out.append(f"{m.group(2)}={v}")
                continue
            out.append(line)
        # 2. commented-out lines "# KEY=..." take the value in place (keeps the documentation next to it)
        if pending:
            for i, line in enumerate(out):
                m = _KEY_RE.match(line)
                if m and m.group(1) and m.group(2) in pending and pending[m.group(2)] is not None:
                    out[i] = f"{m.group(2)}={pending.pop(m.group(2))}"
        # 3. the rest at the end
        for k, v in pending.items():
            if v is not None:
                out.append(f"{k}={v}")
        _write_private(f, "\n".join(out) + "\n")


def _write_private(f: Path, text: str) -> None:
    """Replaces f atomically with a file readable by its owner only (0600), whatever the mode of the old one
    (issue #17: .env holds passwords and API keys). The temporary file is created 0600 from the start, in the
    same folder, and removed if anything fails; a symbolic link at f is replaced, never followed."""
    fd, tmp = tempfile.mkstemp(prefix=f".{f.name}.", suffix=".tmp", dir=f.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, f)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# ── Admin password ────────────────────────────────────────────────────────────

def hash_password(password: str) -> str:
    salt = secrets.token_hex(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), PBKDF2_ITERATIONS)
    # ":" separators: "$" would be read as a variable by docker compose in .env
    return f"pbkdf2_sha256:{PBKDF2_ITERATIONS}:{salt}:{dk.hex()}"


def check_hash(password: str, stored: str) -> bool:
    try:
        algo, it, salt, digest = stored.split(":")
        if algo != "pbkdf2_sha256":
            return False
        dk = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), int(it))
        return secrets.compare_digest(dk.hex(), digest)
    except (ValueError, TypeError):
        return False


_STARTED = time.monotonic()


def password_file_value() -> str:
    """Content of UI_PASSWORD_FILE (e.g. a Docker secret): a password, or a hash made by manage.py."""
    path = get("UI_PASSWORD_FILE")
    if not path:
        return ""
    try:
        return Path(path).read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def password_mode() -> str:
    """'hash' (UI_PASSWORD_HASH), 'file' (UI_PASSWORD_FILE), 'plain' (old UI_PASSWORD) or 'none' (no account yet)."""
    if is_set("UI_PASSWORD_HASH"):
        return "hash"
    if password_file_value().lower() not in PLACEHOLDER_PASSWORDS:
        return "file"
    if get("UI_PASSWORD", "").strip().lower() not in PLACEHOLDER_PASSWORDS:
        return "plain"
    return "none"


def username() -> str:
    return get("UI_USERNAME", "admin")


def credentials_id() -> str:
    """Changes with the user name or the stored password: the sessions are tied to it (ui/sessions.py)."""
    mode = password_mode()
    stored = {"hash": lambda: get("UI_PASSWORD_HASH"), "file": password_file_value, "plain": lambda: get("UI_PASSWORD")}
    return "\0".join((username(), mode, stored[mode]() if mode in stored else ""))


def check_credentials(user: str, password: str) -> bool:
    ok_user = secrets.compare_digest(user.encode(), username().encode())
    mode = password_mode()
    if mode == "hash":
        ok_pass = check_hash(password, get("UI_PASSWORD_HASH"))
    elif mode == "file":
        stored = password_file_value()
        ok_pass = (check_hash(password, stored) if stored.startswith("pbkdf2_sha256:")
                   else secrets.compare_digest(password.encode(), stored.encode()))
    elif mode == "plain":
        ok_pass = secrets.compare_digest(password.encode(), get("UI_PASSWORD").encode())
    else:
        return False
    return ok_user and ok_pass


def set_admin(user: str, password: str) -> None:
    set_values({"UI_USERNAME": user, "UI_PASSWORD_HASH": hash_password(password), "UI_PASSWORD": None})


def welcome_window_minutes():
    """Minutes after the start during which the account can be created in the browser (0 = no limit)."""
    try:
        minutes = max(0.0, float(get("FIRST_RUN_WINDOW_MINUTES", "30")))
    except ValueError:
        minutes = 30.0
    return int(minutes) if minutes == int(minutes) else minutes


def welcome_open() -> bool:
    """No account yet and still within the window: /welcome lets the first visitor create it."""
    if password_mode() != "none":
        return False
    minutes = welcome_window_minutes()
    return minutes == 0 or time.monotonic() - _STARTED < minutes * 60


# ── First run ─────────────────────────────────────────────────────────────────

def has_subscribers() -> bool:
    if not config.USERS_DIR.exists():
        return False
    return any((d / "profile.json").exists() for d in config.USERS_DIR.iterdir()
               if d.is_dir() and d.name != "example")


def setup_pending() -> bool:
    """The wizard opens on the first run: no account yet, or SETUP_COMPLETED not true and no subscriber
    yet (an instance set up by hand, with subscribers, is not interrupted)."""
    if password_mode() == "none":
        return True
    return not get_bool("SETUP_COMPLETED") and not has_subscribers()
