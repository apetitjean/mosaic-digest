import subprocess
from config import GIT_DIR
import settings_store


def commit(message: str, files: list[str]) -> bool:
    """Commits the files changed from the UI, only when GIT_AUTOCOMMIT is on."""
    if not settings_store.get_bool("GIT_AUTOCOMMIT"):
        return False
    try:
        subprocess.run(
            ["git", "-C", str(GIT_DIR), "add"] + files,
            check=True, capture_output=True
        )
        subprocess.run(
            ["git", "-C", str(GIT_DIR), "commit", "-m", message],
            check=True, capture_output=True
        )
        return True
    except subprocess.CalledProcessError:
        return False
