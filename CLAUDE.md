# Mosaic — context for AI agents

Claude Code loads this file automatically; any other AI agent should read it first. It documents the architecture and the invariants so that no session has to reverse-engineer the code.

---

## Open source constraints

Mosaic is a public open source project: anyone must be able to install it on a Linux + Docker server.

- **No hard-coded IP or infrastructure URL**: everything (`OLLAMA_URL`, …) comes from `.env`.
- **No machine-specific absolute paths**: the root is `MOSAIC_DIR` on the host (otherwise the scripts' folder) and `/data` in the UI container.
- **Configuration only through `.env`**: no secret and no infrastructure value in the source code. Document every new variable in `.env.example`.
- **Portable PowerShell**: `.ps1` scripts run with `pwsh` (PowerShell 7+) on Linux, with no Windows dependency and no module outside pwsh 7.
- **Optional services degrade gracefully**: OpenRouter, OpenAI-compatible server, Cloudflare tracking, tides. Ollama alone must work with no cloud key.
- **Generic variable names** (`OLLAMA_URL`, not the name of a machine).
- **English** for code, comments, logs, documentation and commit messages. Everything a reader sees goes through the translation layers (below).

> **Versions**: `$ScriptVersion` (generator and digest), `APP_VERSION` (`ui/config.py`), `CHANGELOG.md`

---

## Overview

Multi-user daily newsletter. Two generation modes:
- **Local**: Ollama (`OLLAMA_URL`, local or on another machine)
- **OpenAI-compatible** (`openai`): any server speaking `/v1/chat/completions` (LM Studio, llama.cpp, vLLM, LocalAI, OpenAI, Mistral…) — `OPENAI_BASE_URL`, `OPENAI_API_KEY`
- **Cloud**: OpenRouter (optional) — Gemini, Claude Haiku, etc.

For each user:
1. Collect RSS/YouTube articles (last 48 hours)
2. LLM scoring 1-10 (pass 1) against the user's profile
3. Keep articles ≥ threshold, cap per category
4. Summaries from a second LLM call (pass 2), plus the highlights
5. HTML (e-mail) + Markdown (archive)
6. Send with `Mail-Transport.ps1`: direct SMTP (`SMTP_HOST`…) or msmtp; neither set: archived only
7. Open tracking with a Cloudflare Worker pixel (optional)

## Localisation

| Layer | Files | Rule |
|-------|-------|------|
| Newsletter texts | `i18n/newsletter.<lang>.json`, loaded by `Mosaic-I18n.ps1` | Flat keys, .NET `{0}` placeholders. `en` is the base, other languages overlay it. Use `Tr 'key' args…` for every visible text |
| Prompts | `prompts/<lang>/scoring.txt`, `summaries.txt`, `highlights.txt` | `Get-PromptPath` falls back to `prompts/en/`. Keep the JSON keys (`scores`, `resumes`, `faits`) identical in every language: the parser depends on them |
| Language name sent to the LLM | `Get-LanguageName` | `llm.language_name` of the loaded strings, else the English culture name (`Russian`) |
| Admin interface | `ui/i18n.py`, `ui/locales/fr.json` | English text is the key: `{{ _("Save") }}` in templates, `t(request, "…")` in `main.py`. Add every new English string to `fr.json`. JS strings: `{{ _("…")|tojson }}` |

- The profile `language` (default `DEFAULT_LANGUAGE` from `.env`, else `en`) drives the newsletter strings, the prompts and the geocoding language. Strings are reloaded for each user (`Import-MosaicStrings`).
- Category emoji and colour come from `feeds.json` (`emoji`, `color`); without a colour, `Get-CategoryMeta` picks a stable colour from a palette.
- The name-day line (French calendar) is shown to French readers only; tides (api-maree.fr) cover the French coast.

## Two LLM passes

The **two-pass** design is intentional and must be kept:

| Pass | Default global model | Provider | Prompt |
|------|----------------------|----------|--------|
| 1. Scoring | `gemma4:e4b` | `ollama` (`DEFAULT_SCORING_PROVIDER`) | `prompts/<lang>/scoring.txt` |
| 2. Summaries | `gemma4:e2b` | `ollama` (`DEFAULT_RESUMES_PROVIDER`) | `prompts/<lang>/summaries.txt` + `profile.description` |

The global providers are set in `.env`. Per-user overrides use the `or_*` fields of `profile.json`.

## Variants

Highest priority first:

Computed by `Get-ModelVariants`:

1. **Per-user override** (`or_provider` = `openrouter`|`openai`, `or_scoring_model`, `or_resumes_model`), only when `or_enabled=true`
   - `or_mode=replace` (default) → 1 newsletter with the override models
   - `or_mode=compare` → 2 newsletters (override + global models; variants named `<provider>` and `local`)
2. **`compare_variants`** (advanced, set by hand in `profile.json`) → N newsletters
3. **Default** → 1 newsletter with the global providers/models of `.env`

## Pipeline (`Invoke-NewsletterGeneration.ps1`)

For each user, in this order:

1. **RSS/YouTube collection** — `Get-FeedItems`. Reads `feeds.json` + the profile's `feed_overrides`. Last 48 hours, at most `MAX_PER_FEED` per feed. A failure logs `Fetch error [RSS|YouTube] <name>: <reason>` (the UI parses this line to flag broken feeds).
2. **De-duplication** — `Get-UserSeenUrls`. Reads `users/<n>/seen_articles.json`, 7-day window. The URL is the identity key.
3. **Articles vs YouTube videos** — split by a regex on the URL.
4. **Scoring** — `Invoke-LLMCall` with `provider=ollama|openai|openrouter` (`openai` and `openrouter` share the `/chat/completions` code). Returns `{ "scores": { "C01": 8, ... } }`. All articles and videos are scored.
5. **Score filter** — keeps score ≥ `score_threshold` (default 7). With fewer than `min_articles_kept` (default 3), adds the next best and logs a WARN `Scores < 7 accepted…`.
6. **`max_per_cat` cap** — sorts by score DESC then date DESC, keeps N per category. **The final selection is made HERE, in PowerShell, not by the LLM.**
7. **Summaries** — `Invoke-LLMCall` in batches of `RESUME_BATCH_SIZE`. The LLM gets the ALREADY filtered list and must summarise EACH article.
8. **HTML** — `Build-NewsletterHtml`, iterating over `$filteredArticles`.
9. **Markdown archive** — `Save-MarkdownArchive`. Regexes with inline `(?si)` (invariant 3).
10. **Mark as seen** — `Save-UserSeenUrls` runs **BEFORE** `Send-Newsletter`: if sending fails, the articles are still marked as seen.
11. **E-mail** — `Send-Newsletter` → `Mail-Transport.ps1` (direct SMTP when `SMTP_HOST` is set, else msmtp with `MSMTP_ACCOUNT` or the default account). Data passes through environment variables (`MOSAIC_HTML_FILE`, `MOSAIC_MAIL_FROM`, …) to avoid injection.
12. **Scoring report** — `Save-ScoringReport` in `users/<n>/reports/` (non-blocking).

## Critical invariants (do NOT break)

### 1. The summaries LLM does NOT select

`summaries.txt` tells the LLM that the list is ALREADY filtered and that it must write EXACTLY `{{ARTICLE_COUNT}}` summaries, one per article. Selection happens in PowerShell only.

**Why**: when the prompt let the LLM select, it silently dropped up to 37% of the articles. Do NOT reintroduce selection in this prompt, in any language.

### 2. Post-LLM check

After parsing the summaries JSON, the code computes the missing keys. If any and attempts remain: targeted retry with a stricter prompt. Required log: `Summaries received: X/Y`.

### 3. HTML→Markdown regexes use inline `(?si)`

In `Save-MarkdownArchive`, EVERY pattern starts with `(?si)`. Passing `'IgnoreCase,Singleline'` as the 4th argument of `[regex]::Replace()` does NOT apply Singleline (this bug once truncated the archives).

### 4. Categories are off by default

A category is active ONLY when listed in `profile.categories`. `null` = no active category.

### 5. Per-user lock

`.locks/<username>.lock` (1-hour timeout). If a manual test crashed, check `<root>/.locks/`.

### 6. Tides — time computed from the index

`ConvertFrom-Json` turns ISO `+02:00` timestamps into UTC `[DateTime]`: the time zone is lost. In `Get-LocalExtrema`, times come from the index: `data[i]` = local midnight + `i×10 min` (the API is called with `from=T00:00&step=10&tz=Europe/Paris`). Formula: `'{0:D2}:{1:D2}' -f [int][math]::Floor($i*10/60), ($i*10%60)`. Do not use `[int]()` alone (it rounds) nor `[datetime]$_.time` (it loses the time zone).

### 7. Prompt JSON keys

The prompts of every language ask for the same JSON keys (`scores`, `resumes`, `faits`) and the article index labels come from the strings (`llm.idx.*`). Translating a prompt must not translate these keys.

## User configuration (`users/<n>/`)

| File | Role |
|------|------|
| `profile.json` | Profile |
| `seen_articles.json` | URLs already seen + date (7-day retention) |
| `reports/scoring-*.md` | Scoring report of each run |

### `profile.json` fields

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `name` | ✓ | — | First name shown |
| `email` | ✓ | — | Recipient |
| `enabled` | | `true` | On/off |
| `language` | | `DEFAULT_LANGUAGE` (`en`) | Newsletter language (any culture code: `en`, `fr`, `de`…). `lang` is accepted too |
| `categories` | | `null` | Active categories. `null` ≠ "all" |
| `category_order` | | `null` | Display order |
| `max_per_cat` | | `6` | Max articles per category |
| `max_videos_per_cat` | | `3` | Max YouTube videos per category |
| `a_retenir_max` | | `3` | Number of highlights (1-5) |
| `delivery_time` | | — | Delivery time `"HH:MM"` (`MOSAIC_TIMEZONE`) |
| `frequency`, `weekly_day` | | `daily`, `5` | See the scheduler section |
| `feed_overrides` | | `{}` | Per-feed overrides |
| `think_scoring`, `think_resumes` | | unset | `true`/`false`: turns the model's reasoning on/off for scoring / for summaries and highlights. Wins over `OLLAMA_THINK_*`; unset: global setting |
| `score_offset` | | unset | Integer added to the scores (kept within 1-10), applied once right after scoring: `2` for a model without reasoning. Wins over `SCORE_OFFSET` |
| `description` | | `""` | User profile injected in `{{USER_PROFILE}}` (scoring and every summaries batch: a longer text makes every generation longer). Max `config.PROFILE_DESCRIPTION_MAX` = 4000 characters, checked by the page and the server |
| `score_threshold` | | `7` | Minimum score (1-10) |
| `min_articles_kept` | | `3` | Kept even below the threshold |
| `weather_enabled` | | `false` | Weather / ephemeris / tides block |
| `weather_city` | | `""` | Reference town (Open-Meteo geocoding, in the newsletter language) |
| `weather_country_code` | | `"FR"` | Country code |
| `weather_ephemeris` | | `true` | Sunrise/sunset, moon phase |
| `weather_nameday` | | `true` | Name day (French readers only) |
| `weather_tides` | | `false` | Tide times (French coast) |
| `weather_tides_city` | | `""` | Town for the tides (empty: `weather_city`). Ports missing from the API: `tides-local-ports.json` (reference port + offset) |
| `weather_tides_offset_min` | | _(auto)_ | Manual offset in minutes |
| `or_provider` | | `openrouter` | Provider of the override: `openrouter` or `openai` |
| `or_scoring_model` | | `""` | Override scoring model |
| `or_resumes_model` | | `""` | Override summaries model (scoring one when empty) |
| `or_enabled` | | `false` | Use the override |
| `or_mode` | | `replace` | `replace` = instead of the global models, `compare` = 2 newsletters |
| `compare_variants` | | — | Advanced: `[{name, scoring_provider, scoring_model, resumes_provider, resumes_model}]` |

## UI (FastAPI + Jinja2, Docker)

- **Volume**: `MOSAIC_DIR` → `/data` in the container. The Python code is in the image → **Docker rebuild after any change under `ui/`**.
- **Settings**: one `.env` at the root of the Mosaic folder (`/data/.env`), read and written through `ui/settings_store.py` at each use (no restart). A key that `.env` leaves empty falls back to the container environment (and an optional `ui/.env` in compose). Writes keep comments and order and reuse a commented `# KEY=` line.
- **Auth**: HTTP Basic. `UI_USERNAME` + `UI_PASSWORD_HASH` (PBKDF2, `pbkdf2_sha256:<iter>:<salt>:<hex>`, ":" because compose reads `$` in `.env`); `UI_PASSWORD_FILE` (password or hash in a file, Docker secret) and a plain `UI_PASSWORD` still work (`settings_store.password_mode()`: hash > file > plain > none). No account: `verify` sends every GET to `/welcome` (no auth), where the first visitor creates it, only within `FIRST_RUN_WINDOW_MINUTES` (30, float, 0 = no limit) of the process start; POSTs get 403. Any non-GET request whose `Origin`/`Referer` names another host than `Host` (or `X-Forwarded-Host`) gets 403 (`same_origin_writes` middleware: cross-site forms). `ui/manage.py`: `set-password` (rescue, `--stdin`), `hash-password` (unattended installs).
- **Setup wizard**: `/setup/1..6` (language, AI engine, e-mails, feeds, subscriber, summary; the account is created before, on `/welcome`), shown while `setup_pending()` (no account, or `SETUP_COMPLETED` not true and no subscriber). Its forms are the macros of `templates/_settings_forms.html`, also used by the Settings tabs General / AI settings / E-mails / Security (classic `nav-tabs`); they post to `/settings/general|security|ai-engine|mail` with a `next` field. Test buttons send the typed values (nothing saved): `POST /settings/test-server` (address/key → models of the server), `/settings/test-llm` (one model), `/settings/test-mail`; `GET /settings/ollama-pull/size` (download size from the Ollama registry manifest, `OLLAMA_REGISTRY_URL` for the tests) then `POST /settings/ollama-pull` + `GET /settings/ollama-pull/status` install a model (Ollama `/api/pull` in a thread, progress polled). The ★ marks only the exact recommended names (`MODEL_RECO`): QAT variants measured worse in fast mode, the form warns when one is chosen with it. Tests: `tests/Test-Setup.ps1`.
- **Delivery status**: the generator writes `archives/<folder>/delivery.json` (`sent` / `archived` / `failed` per day, `-digest` for the digest). Without e-mail settings (`Test-MailConfigured` in `Mail-Transport.ps1`: no `SMTP_HOST`, no msmtp account) the newsletter is archived only, the run does not fail. The dashboard and the subscriber page link the latest archive (📖, shown inline by `/users/<dir>/archives/<date>.html`) with a "not sent" badge.
- **Subscriber folder**: `user_dirname()` (lower case, accents removed, `_` for spaces). `POST /users/<dir>/rename` moves `users/` and `archives/` (refused while a job of that subscriber is queued or running); the generator archives under the folder name too.
- **Language**: `mosaic_lang` cookie set by `/lang/<code>` (no sign-in, so it works on `/welcome`), else `UI_LANGUAGE`, else (while it is empty) the browser `Accept-Language`, else English.
- **Rebuild**: `docker compose up -d --build`.
- **Prompts**: `/settings?plang=<lang>` edits `prompts/<lang>/*.txt`; `POST /settings/prompt/{scoring|summaries|highlights}` only accepts known kinds and existing language folders.

| Route | Description |
|-------|-------------|
| `/` | Dashboard |
| `/feeds` | Feeds and categories, feed health |
| `/users/<name>` | User profile: one form posted to `POST /users/<dir>` (description included as `profile_description`; `then=generate` saves then drops the trigger file). Cards: description (`forms.description_help`: tips + examples, also on `/users/new` and wizard step 5), delivery, categories, content, folded advanced (`#userAdvanced`: other models `or_*` with an "active" badge, article memory), follow-up. `POST /users/<dir>/description` is kept for scripts |
| `/settings` | Tabs General, AI settings, E-mails, Security. AI settings = server (`ai_form`), model and fast mode of each pass (`/settings/models`, `fast_fields`), thresholds, and a folded « Advanced settings » block: context sizes (`/settings/context`, warns when `0` is set on a model whose Modelfile has no `num_ctx`, via Ollama `/api/show`) and prompts per language. Anchors `#models`, `#thresholds`, `#context`, `#scoring`… open the right tab and section |
| `/setup/<1-6>` | First-run wizard (always reachable from Settings) |
| `POST /settings/test-mail` | Sends a test e-mail with the saved SMTP settings (JSON) |
| `/tracking` | Open heatmap (Cloudflare KV) |
| `/logs` | Live logs |
| `/api/status` | JSON status of the running generations |
| `/users/<name>/archives/<file>` | HTML archives |
| `/lang/<code>` | Switches the interface language |

## Conventions

### Versioning
- `$ScriptVersion` in `Invoke-NewsletterGeneration.ps1` and `Invoke-DigestGeneration.ps1`; `APP_VERSION` in `ui/config.py`
- `CHANGELOG.md`: `## [X.Y.Z] - YYYY-MM-DD`
- **Bump the version on every code change, update the changelog and the docs, in the same commit.**
- **Releases**: follow `CONTRIBUTING.md` › *Releasing*, the only reference for the release process.

### Checks before committing
- **PowerShell**: `pwsh tools/ast_check.ps1 -FilePath <file>`
- **Tests**: `pwsh tests/Test-*.ps1` (no network, no LLM; `Test-UiSmoke.ps1` needs the UI requirements) — also run by CI (`.github/workflows/ci.yml`)
- **Python**: `python3 -c "import ast; ast.parse(open('ui/main.py').read())"`
- **No e-mail**: `-MockAI` (~30 s, simulated scores) or `-TestMode` (real generation, nothing sent)

### Ollama models
Public models by default (`gemma4:e4b`, `gemma4:e2b`). The context window is sent with each Ollama call (`num_ctx` = `OLLAMA_NUM_CTX_SCORING` 48000 / `OLLAMA_NUM_CTX_RESUMES` 20480; `0` = the model's own setting). `modelfiles/Modelfile.example` shows a custom model (e.g. to pin `num_thread`).

### Docker install (`docker-compose.yml`)
- `ui` (FastAPI, `ui/Dockerfile`): repository mounted on `/data`; `worker` (`docker/worker.Dockerfile`, PowerShell 7.5; Python 3 only for direct SMTP): repository mounted on `/opt/mosaic`, runs `tools/Start-MosaicWorker.ps1` (scheduler every minute, YouTube cache at `YT_CACHE_REFRESH_UTC`) instead of cron; `ollama` only with `--profile ollama`
- Shared log in the `logs` volume (`MOSAIC_LOG_FILE=/var/log/mosaic/newsletter.log`); every script and the interface honour `MOSAIC_LOG_FILE`
- The scheduler starts `pwsh` itself (`PWSH`), so "Generate now" works through the worker: the interface only writes the trigger file
- Docker Compose is the only supported install (no host install, no cron)
- Demo: `tools/Invoke-Demo.ps1` (temporary `demo-<lang>` reader, `-MockAI`, HTML in `demo/` via `MOSAIC_TEST_OUTPUT_DIR`)

### YouTube feeds (cache)
- YouTube answers `404` on its RSS feeds at some hours (mostly ~03:00-06:45 UTC): without protection, night newsletters have no videos
- `Youtube-Feeds.ps1` (functions, dot-sourced) caches each feed in `cache/youtube/<channel_id>.xml`; `Update-YoutubeCache.ps1` refreshes the whole cache (several passes on failures) and must run **during the day**: the worker runs it at `YT_CACHE_REFRESH_UTC` (11:00 and 20:30 UTC by default)
- At generation time: a cache newer than `YT_CACHE_PREFER_HOURS` (12 h) is used without a request; otherwise a direct request with retries (circuit breaker after 5 failed feeds in a row), then a fallback cache younger than `YT_CACHE_MAX_HOURS` (72 h). The log shows `[YouTube] feeds: N from cache, N live, N from the fallback cache, N failed`

### Scheduler
- `tools/Invoke-MosaicScheduler.ps1` (PowerShell) runs one pass every minute: in the worker loop (dot-sourced once, `Invoke-SchedulerTick`), with `MOSAIC_DIR` and `MOSAIC_TIMEZONE`
- Reads each profile's `delivery_time` → starts the generation ~25 min before
- Profile `frequency` (case-insensitive; any other value = `daily`):
  - `daily`: regular newsletter Monday to Saturday; **on Sunday, the digest only** (`Invoke-DigestGeneration.ps1`), at the usual `delivery_time`. If the digest cannot be built or sent, it falls back to the regular newsletter
  - `weekly`: regular newsletter on `weekly_day` only (0 = Monday … 6 = Sunday), **never a digest**
- Global queue (one generation at a time) to avoid Ollama contention; state in `queue.json`
- Running jobs are found in `/proc` by their exact command line (`Invoke-NewsletterGeneration.ps1 -User <dirname>`, exact user name); generations are started detached through `/bin/sh`, output appended to `MOSAIC_LOG_FILE`
- `queue.json` is replaced atomically (temporary file then move): the interface reads it at any time
- Tests: `tests/Test-Scheduler.ps1` (clock injected with `-Now`, launcher replaced through `$script:JobLauncher`)

## Known pitfalls

- **Short context** truncates long prompts → failed scoring or summaries. Ollama's own default is far too small: keep `OLLAMA_NUM_CTX_*` (48k / 20k) or a Modelfile with a large `num_ctx`.
- **Broken LLM JSON**: 3 attempts (temperature 0.3, 0.3, 0.1 + strict prompt). Title-only fallback after that.
- **RSS feed in 404**: shown in the UI with a ⚠ badge. No automatic removal — admin decision.
- **`[int](x/60)` rounds**: for an integer division in PowerShell, use `[int][math]::Floor(x/60)`.
- **`"$var:"` in a PowerShell string** is read as a scope qualifier: write `"${var}:"`.
- **Stale lock**: if a manual generation crashed, check `<root>/.locks/`.

## Open tracking (pixel)

```
HTML e-mail → <img src="https://mosaic-track.<account>.workers.dev/t/{token}">
                  ↓ (when the e-mail is opened)
     Cloudflare Worker → KV namespace
                  ↓
     UI /tracking → reads KV through the Cloudflare API → calendar heatmap
```

**Token**: `base64url("{username}:{date}")` (unsigned).
**KV key**: `{username}:{date}` (e.g. `alice:2026-06-23`)
**Variables** in `.env`:
```
TRACKING_URL=https://mosaic-track.<account>.workers.dev
CF_ACCOUNT_ID=<Cloudflare account id>
CF_API_TOKEN=<Workers KV Edit token>
CF_KV_NAMESPACE_ID=<KV namespace id>
```

## Reference files

| Path | Role |
|------|------|
| `Invoke-NewsletterGeneration.ps1` | Main pipeline |
| `Invoke-DigestGeneration.ps1` | Sunday digest |
| `Mosaic-I18n.ps1` | Strings, language names, prompt lookup, category meta |
| `i18n/newsletter.<lang>.json` | Newsletter texts |
| `prompts/<lang>/summaries.txt` | Summaries prompt (NEVER put selection back in it) |
| `prompts/<lang>/scoring.txt` | Scoring prompt |
| `prompts/<lang>/highlights.txt` | Highlights prompt |
| `ui/locales/fr.json` | French translation of the interface |
| `feeds.json` | Categories + feeds (not versioned) |
| `.env` | Secrets and global configuration (not versioned) |
| `CHANGELOG.md` | Version history |
| `ROADMAP.md` | Planned work |
| `MOSAIC_LOG_FILE` | Current log (`/var/log/mosaic/newsletter.log`, `logs` volume) |

## Recommended workflow

1. Read this file + `CHANGELOG.md`
2. Read the source file before changing it (do not guess the code)
3. Check the PowerShell AST after any `.ps1` change, run the tests
4. Bump the version + update `CHANGELOG.md` and the docs
5. Commit, then rebuild (`docker compose up -d --build`)
6. Test with `-MockAI`, then check the log (`MOSAIC_LOG_FILE`)
