"""Feeds moved from one category to another, in feeds.json and in the profiles of the readers.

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
    urls = lambda data, name: [f["url"] for c in data["categories"] if c["name"] == name for f in c.get("feeds", [])]
    followed = list(profile.get("categories") or [])
    overrides = copy.deepcopy(profile.get("feed_overrides") or {})
    order = list(profile.get("category_order") or [])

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

    changed = {}
    if followed != (profile.get("categories") or []):
        changed["categories"] = followed
    if overrides != (profile.get("feed_overrides") or {}):
        changed["feed_overrides"] = overrides
    if order != (profile.get("category_order") or []):
        changed["category_order"] = order
    profile.update(changed)
    return bool(changed)
