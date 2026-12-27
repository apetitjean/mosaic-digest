"""Requests to other servers made for a page (issue #61): without Internet access a page still displays, within a few
seconds, and says what it could not read."""
import time
from concurrent.futures import ThreadPoolExecutor, TimeoutError as WaitTimeout
from urllib.parse import urlparse
import httpx
from i18n import t

# Longest wait of a page for another server
PAGE_SECONDS = 4
# Checks asked by a click: a server that does not accept the connection is given up quickly, a slow one is not
CLICK_TIMEOUT = httpx.Timeout(10, connect=5)

_POOL = ThreadPoolExecutor(max_workers=16, thread_name_prefix="net")


def within(function, *args, default=None, seconds: float = PAGE_SECONDS):
    """Result of a call to another server, or `default` when it takes longer. The timeouts of httpx do not cover the
    search for the address of the server (DNS), which can last much longer when the Internet access is down.
    Not to be called from a function already run by `within` (same threads)."""
    try:
        return _POOL.submit(function, *args).result(timeout=seconds)
    except WaitTimeout:
        return default


def together(*functions, default=None, seconds: float = PAGE_SECONDS) -> list:
    """Results of several calls made at the same time, `default` for each one that takes longer."""
    end = time.monotonic() + seconds
    results = []
    for future in [_POOL.submit(f) for f in functions]:
        try:
            results.append(future.result(timeout=max(0, end - time.monotonic())))
        except WaitTimeout:
            results.append(default)
    return results


def error_text(request, error: Exception, url: str) -> str:
    """Message for a failed request: a clear sentence when the server could not be reached, else the error itself."""
    if isinstance(error, (httpx.TransportError, OSError)) and not isinstance(error, httpx.UnsupportedProtocol):
        host = urlparse(url).hostname or url
        return t(request, "No answer from {host}: check the address, and that the Mosaic server has Internet access.", host=host)
    return str(error)
