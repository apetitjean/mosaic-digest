# Roadmap — Mosaic

Open items only. Ideas and contributions are welcome: open an issue to discuss one before starting.

Value: ⭐ to ⭐⭐⭐ · Effort: very low / low / medium / high

---

## Product

### Generation failure alerts ⭐⭐⭐ — low
When a generation fails (LLM down, empty newsletter, SMTP error), nobody knows until the reader notices. Send a short e-mail to an admin address (`ADMIN_EMAIL` in `.env`) with the end of the log.

### One-click unsubscribe ⭐⭐ — very low
A `List-Unsubscribe` mailto header is already sent. Missing: a link in the footer to `/unsubscribe?user=X&token=Y`, with a token signed by HMAC (`UNSUBSCRIBE_SECRET` in `.env`) that sets `enabled: false` in the profile. It needs the public address of the interface (`UI_URL`, to add to `.env` and to the setup wizard).

### Per-article feedback ⭐⭐⭐ — medium
👍/👎 links under each article, recorded per reader and fed back into the scoring prompt (preferred / disliked topics) so that the selection learns from the reader.

### Generation statistics on the dashboard ⭐⭐ — medium
Last runs per reader: duration, number of articles collected / scored / kept, models used, errors. The scoring reports already hold most of it.

### Newsletter preview before sending ⭐ — medium
Generate in test mode from the interface and show the HTML, without sending or marking articles as seen.

### Order of the categories in the newsletter ⭐⭐ — low
Choose in which order the categories appear in the generated newsletter. The generator already follows
`category_order` in `profile.json`, but nothing sets it from the interface: today the order is the one of
`feeds.json`. To do: a drag-and-drop list (or ▲/▼ buttons) on the subscriber page, and the same on the
Feeds page to set the default order of `feeds.json`; the digest should follow the same order instead of
sorting the categories by best score.

### OPML export of the feeds ⭐ — very low
A download of `feeds.json` as OPML, to move the feeds to another reader.

---

## Languages

### More newsletter languages ⭐⭐ — low each
Any language already works through the English prompts and strings. A native experience needs `i18n/newsletter.<lang>.json` and `prompts/<lang>/` (German, Spanish, Italian first). Contributions by native speakers are welcome.

### Tides and name days outside France ⭐ — medium
Tides use api-maree.fr (French coast) and the name day uses the French calendar. A provider interface would allow other countries.

---

## Technical

### Retry on Ollama calls ⭐⭐ — low
A transient Ollama error fails the whole generation. Wrap the calls with 3 attempts and an exponential backoff.

### Docker healthcheck ⭐⭐ — low
`/api/status` exists; add a Docker `HEALTHCHECK` and an Ollama reachability indicator on the dashboard.

### Archive rotation ⭐ — very low
Delete archives and scoring reports older than N days (`ARCHIVE_RETENTION_DAYS`).

### Structured logs ⭐ — medium
Optional JSON log lines, for log collectors.

### Development volume ⭐⭐ — very low
A compose override that mounts `ui/` and starts uvicorn with `--reload`, so that UI changes need no rebuild.

---

## Experimental

### Audio summary (podcast) ⭐⭐⭐ — high
A spoken version of the newsletter (LLM dialogue + local text-to-speech). A first prototype exists outside this repository; it will come in once the result is good enough.
