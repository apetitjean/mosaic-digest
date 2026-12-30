"""Feeds moved from one category to another, and categories merged, in feeds.json and in the profiles of the readers.

Whatever the move, a reader keeps the feeds they received, and does not get one they had left out. In a profile,
"categories" lists the categories followed, and "feed_overrides" the addresses chosen in one of them; no address
(or an empty list) means the whole category.
"""
import copy

from feed_catalog import normalized_url


def take(data: dict, chosen: list[dict]) -> list[tuple[str, dict]]:
    """Removes the chosen feeds ({"category", "name", "url"}) from their category; returns (category, feed) for
    each one found. One entry at a time: a category may hold the same address twice."""
    taken = []
    for item in chosen:
        feeds = next((c.get("feeds", []) for c in data["categories"] if c["name"] == item["category"]), [])
        feed = next((f for f in feeds if f.get("url") == item["url"] and f.get("name") == item["name"]), None)
        if feed is not None:
            feeds[:] = [f for f in feeds if f is not feed]
            taken.append((item["category"], feed))
    return taken


def move(data: dict, chosen: list[dict], target: str) -> tuple[list[dict], int]:
    """Moves the chosen feeds to the end of the category "target", which exists. A feed that it already has is only
    removed from the other category. Returns the moves ({"category", "url", "new_url"}) and how many were already there."""
    taken = take(data, [c for c in chosen if c["category"] != target])
    feeds = next(c for c in data["categories"] if c["name"] == target).setdefault("feeds", [])
    present = {normalized_url(f.get("url", "")): f["url"] for f in feeds}
    moves, already = [], 0
    for category, feed in taken:
        key = normalized_url(feed["url"])
        if key in present:
            already += 1
        else:
            present[key] = feed["url"]
            feeds.append(feed)
        moves.append({"category": category, "url": feed["url"], "new_url": present[key]})
    return moves, already


def update_profile(profile: dict, moves: list[dict], target: str, before: dict, after: dict) -> bool:
    """Applies the moves to a profile; before and after: feeds.json before and after them. Returns whether it changed."""
    followed, overrides, order = _read(profile)

    kept, left_out = [], []   # addresses in the target category
    for m in moves:
        if m["category"] in followed:
            choice = overrides.get(m["category"])
            (kept if not choice or m["url"] in choice else left_out).append(m["new_url"])
    left_out = [u for u in left_out if u not in kept and u not in urls(before, target)]

    def unfollow(name):
        overrides.pop(name, None)
        followed[:] = [c for c in followed if c != name]
        order[:] = [c for c in order if c != name]

    # The category that receives the feeds
    if target not in followed:
        overrides.pop(target, None)
        if kept:
            followed.append(target)
            if order:
                order.append(target)
            if set(kept) != set(urls(after, target)):
                overrides[target] = list(dict.fromkeys(kept))
    elif overrides.get(target):
        overrides[target] += [u for u in dict.fromkeys(kept) if u not in overrides[target]]
    elif left_out:
        overrides[target] = [u for u in urls(after, target) if u not in left_out]
        if not overrides[target]:
            unfollow(target)

    # The categories that lose them: an empty choice would mean the whole category
    for name in {m["category"] for m in moves}:
        if overrides.get(name):
            gone = {m["url"] for m in moves if m["category"] == name} - set(urls(after, name))
            rest = [u for u in overrides[name] if u not in gone]
            if rest:
                overrides[name] = rest
            else:
                unfollow(name)

    return _write(profile, followed, overrides, order)


def merge(data: dict, source: str, target: str) -> tuple[list[dict], int]:
    """Moves every feed of the category "source" to "target", then removes "source". Same result as move()."""
    feeds = next(c for c in data["categories"] if c["name"] == source).get("feeds", [])
    result = move(data, [{"category": source, "name": f.get("name"), "url": f.get("url")} for f in feeds], target)
    data["categories"] = [c for c in data["categories"] if c["name"] != source]
    return result


def merge_effect(profile: dict, source: str, target: str) -> str:
    """What a merge does to a reader: "choice" (they chose feeds one by one in these categories: they keep exactly
    those they receive), "both" (no change), "source" or "target" (they followed this one only: they receive the
    whole merged category), or "" (they follow neither)."""
    followed, overrides, _ = _read(profile)
    names = [n for n in (source, target) if n in followed]
    if any(overrides.get(n) for n in names):
        return "choice"
    if len(names) == 2:
        return "both"
    return "" if not names else "source" if names == [source] else "target"


def merge_profile(profile: dict, moves: list[dict], source: str, target: str, before: dict, after: dict) -> bool:
    """Applies the merge to a profile (see merge_effect). Returns whether it changed."""
    followed, overrides, order = _read(profile)
    effect = merge_effect(profile, source, target)
    new_url = {m["url"]: m["new_url"] for m in moves}
    received = []
    for name in (target, source):
        if name in followed:
            choice = overrides.get(name)
            received += [new_url.get(u, u) if name == source else u for u in urls(before, name) if not choice or u in choice]
    received = list(dict.fromkeys(received))
    overrides.pop(source, None)
    if effect:
        overrides.pop(target, None)
    if effect == "choice" and set(received) != set(urls(after, target)):
        overrides[target] = received
    rename = lambda names: list(dict.fromkeys(target if n == source else n for n in names))
    followed, order = rename(followed), rename(order)
    if effect == "choice" and not received:   # an empty choice would mean the whole category
        overrides.pop(target, None)
        followed, order = [n for n in followed if n != target], [n for n in order if n != target]
    return _write(profile, followed, overrides, order)


def urls(data: dict, category: str) -> list[str]:
    return [f["url"] for c in data["categories"] if c["name"] == category for f in c.get("feeds", [])]


def _read(profile: dict) -> tuple[list, dict, list]:
    return list(profile.get("categories") or []), copy.deepcopy(profile.get("feed_overrides") or {}), list(profile.get("category_order") or [])


def _write(profile: dict, followed: list, overrides: dict, order: list) -> bool:
    changed = {}
    if followed != (profile.get("categories") or []):
        changed["categories"] = followed
    if overrides != (profile.get("feed_overrides") or {}):
        changed["feed_overrides"] = overrides
    if order != (profile.get("category_order") or []):
        changed["category_order"] = order
    profile.update(changed)
    return bool(changed)
