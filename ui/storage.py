"""JSON files shared by the interface and the worker (issue #15).

- write_text_atomic / write_json_atomic: the new content goes to a temporary file in the same folder, is
  flushed to disk, then replaces the old file in one move (os.replace). A reader (the worker) sees the old
  file or the new one, never a half-written one; a crash during the write leaves the old file whole.
- read_json: a damaged file raises DamagedFileError (and writes an ERROR line in the shared log). The
  interface reports it and never writes over it: an administrator's file is fixed by hand or restored."""
import datetime
import json
import os
import tempfile
from pathlib import Path
from typing import Any, Optional


class DamagedFileError(Exception):
    def __init__(self, path: Path, reason: str):
        super().__init__(f"{path}: {reason}")
        self.path = Path(path)
        self.reason = reason


def _log(message: str, level: str = "ERROR") -> None:
    line = f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S} [{level}] [STORAGE] {message}"
    print(line, flush=True)
    try:
        log_file = Path(os.environ.get("MOSAIC_LOG_FILE", "/var/log/newsletter.log"))
        with log_file.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def write_text_atomic(path: Path, text: str, mode: Optional[int] = None) -> None:
    """Replaces path with text in one move. mode: file mode of the new file (default: the old file's, else 0o644)."""
    path = Path(path)
    if mode is None:
        try:
            mode = path.stat().st_mode & 0o777
        except OSError:
            mode = 0o644
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def write_json_atomic(path: Path, data: Any) -> None:
    write_text_atomic(path, json.dumps(data, ensure_ascii=False, indent=2))


def read_json(path: Path) -> Any:
    """Parsed content of path. FileNotFoundError when missing; DamagedFileError when empty or not valid JSON."""
    path = Path(path)
    text = path.read_text(encoding="utf-8-sig")
    try:
        if not text.strip():
            raise ValueError("empty file")
        return json.loads(text)
    except ValueError as e:
        reason = str(e)[:200]
        _log(f"Damaged file {path} ({reason}): left as it is, nothing is written over it until it is fixed or restored")
        raise DamagedFileError(path, reason) from e
