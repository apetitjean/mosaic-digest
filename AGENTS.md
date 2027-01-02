# AGENTS.md — Mosaic (daily AI newsletter)

The single technical reference for anyone changing the code: human contributors and every AI agent (Claude Code, Codex, Gemini, Cursor, Copilot…). Claude Code loads it through `CLAUDE.md`, which only imports this file. Project language: **English** (code, comments, logs, docs, commits).

## Where things are documented

Each fact is written in **one** file only; the others link to it. When a change alters something documented, update that one place.

| File | Holds |
|---|---|
| [`README.md`](README.md) | What Mosaic does, installation, configuration reference (`.env`, `profile.json`, `feeds.json`), languages, admin pages, testing an install without sending e-mail |
| `AGENTS.md` (this file) | Rules for changing the code, implementation, critical invariants, pitfalls, file map |
| [`CONTRIBUTING.md`](CONTRIBUTING.md) | Issues, pull requests, release process |
| [`CHANGELOG.md`](CHANGELOG.md) / [`ROADMAP.md`](ROADMAP.md) | History / planned work |

Read the README first for what the product does and how it is configured; this file does not repeat it.

## Workflow

1. Read this file and `CHANGELOG.md`, then the source file before changing it (do not guess the code).
2. Work on **one branch per change**.
3. Respect the [rules](#rules) and the [critical invariants](#critical-invariants-do-not-break).
4. Write the failing test first, then the code (rule *Tests first*).
5. Run the [checks](#checks-before-committing).
6. Add the change under `## [Unreleased]` in `CHANGELOG.md` and update the docs, **in the same commit** (see [Versioning](#versioning)).
7. Rebuild (`docker compose up -d --build`), test with `-MockAI`, then read the log (`MOSAIC_LOG_FILE`).
8. Pull requests and releases: [`CONTRIBUTING.md`](CONTRIBUTING.md).

## Rules

Mosaic is public open source: anyone must be able to install it on a Linux + Docker server.

- **Languages**: generator, scripts and scheduler in **PowerShell 7** (`pwsh`, portable on Linux: no Windows dependency, no module outside pwsh 7); web interface in **Python** (FastAPI). Do not add another language.
- **State database** (issue #22): the state data live in SQLite, accessed through **`ui/state_db.py` only** (Python standard library `sqlite3`, compatible with Python 3.7 and SQLite 3.22: no `UPSERT`, no `RETURNING`). The worker runs it as a command through `lib/Mosaic.State.ps1` (`Invoke-StateDb`): Python 3 is in the worker image already (direct SMTP), so there is no .NET library and no `sqlite3` tool to ship, and one schema and one migration code serve both sides. This is the one allowed dependency of the PowerShell side on Python; never open the database another way. A schema change is a new step in `MIGRATIONS` with `SCHEMA_VERSION` raised, never an edit of a published step.
- **English** for code, comments, logs, docs and commits. **Every visible text is translatable** (see [Localisation](#localisation)).
- **PowerShell names**: every function, in the scripts and in the tests, is `Verb-Noun` with an approved verb (`Get-Verb`), a singular noun and English words (`Get-FeedItem`, not `Get-FeedItems`; no provider name in a function that works with every provider). `tests/unit/Naming.Tests.ps1` checks it (its `$script:Pending` list of names left to rename is empty since issue #19; keep it so). A short alias is fine where a name is called very often: `Tr` for `Get-LocalizedString`.
- **No hard-coded IP, infrastructure URL or machine-specific path**: the root is `MOSAIC_DIR` on the host (otherwise the scripts' folder) and `/data` in the UI container; generic variable names (`OLLAMA_URL`, not a machine name).
- **Renaming a setting** (`.env` key, `profile.json` key, JSON key asked of the LLM) is a migration: add it to the tables of `lib/Mosaic.Config.ps1` and `ui/config.py`, raise `CONFIG_SCHEMA` when a new step is needed, keep reading the old name until the next major version, and test both names. Never rename one by hand in the code only: installs would lose the setting.
- **Configuration only through `.env`**: no secret and no infrastructure value in the source; document every new variable in `.env.example` and in the README's `.env` table.
- **No secret and no personal data in the repository**: `.env`, `ui/.env`, `feeds.json`, `tides-local-ports.json` and `users/*` (except `users/example/`) are never versioned.
- **Optional services degrade gracefully** (OpenRouter, OpenAI-compatible server, Cloudflare tracking, tides): Ollama alone must work with no cloud key.
- **Docker Compose is the only supported install** (no host install, no cron): after a change under `ui/` or `docker/`, `docker compose up -d --build`.
- **The AI judges and writes, the code decides**: thresholds, caps, de-duplication and delivery stay in PowerShell (see invariant 1).
- **Tests first** for the PowerShell code and for the server side of the interface (routes, forms, files written, HTML returned): write the Pester test, see it fail, then write the code that makes it pass. A bug fix starts with a test that reproduces the bug. Unit tests go in `tests/unit/`, tests through the real interface in `tests/integration/` (see [Checks](#checks-before-committing)). Browser-only behavior has automated Playwright regression tests under `tests/browser/`; run them all once with `python tests/browser/run_tests.py`, and describe any additional manual browser check in the pull request.

## Versioning

- One version number for the whole product, in four places: `$ScriptVersion` in `Invoke-NewsletterGeneration.ps1` and in `Invoke-DigestGeneration.ps1`, `APP_VERSION` in `ui/config.py`, and the latest released `CHANGELOG.md` entry (`## [X.Y.Z] - YYYY-MM-DD`). Semantic Versioning as stated at the top of `CHANGELOG.md`.
- **Every change adds its line under `## [Unreleased]` at the top of `CHANGELOG.md` and updates the docs, in the same commit. It does not change the version.** Changes pile up there until the next release.
- **The version is bumped only when releasing**: the *Unreleased* section becomes `## [X.Y.Z] - YYYY-MM-DD`, with the four places set to that version, in one commit. Several features in one release make one minor version (1.2.0 → 1.3.0), not one per feature.
- **Releases**: follow `CONTRIBUTING.md` › *Releasing*, the only reference for the release process.

## Checks before committing

- **PowerShell**: `pwsh tools/Test-PowerShellSyntax.ps1 -FilePath <file>` for every changed `.ps1`.
- **Python**: `python3 -m py_compile ui/*.py ui/routers/*.py`.
- **Tests** (Pester, no network, no LLM): `pwsh tests/Invoke-Tests.ps1` (`-Suite Unit|Integration`, `-RequireUi` to fail instead of skipping the interface tests). With Docker: `docker compose run --rm worker-test pwsh tests/Invoke-Tests.ps1 -Suite Unit` (service of the `test` profile, never started by `up`).
  - `tests/unit/`: functions of the scripts, one file per area (`Summaries`, `Highlights`, `ScoringRecovery`, `ScoringBatches`, `Selection`, `TopStories`, `Tides`, `Youtube`, `LlmProviders`, `Scheduler`, `LabelsAndDelivery`, `TestHelpers`, `Digest`, `Delivery`, `Storage`, `StateDb`, `RunHistory`, `RunEnvironment`, `Rotation`, `Naming`, `ConfigMigration`, `MarkdownArchive`, `Feeds`).
  - `tests/integration/`: the real interface (uvicorn), which needs `pip install -r ui/requirements.txt`: `UiSmoke` (every page, English and French), `Setup` (account, wizard, settings, renaming), `PathSafety` (subscriber names that try to leave `users/`, see invariant 8), `MosaicUi`, `Digest` (the digest script in preview mode, with a mock Ollama), `EnvAndGit` (`.env` mode, `GIT_AUTOCOMMIT` in a disposable repository), `ProfileValidation` (delivery time and description on creation and update), `Storage` (atomic writes, damaged files, writes at the same time), `ConfigCheck` (configuration check at startup, banners, Logs filter), `SettingNames` (old setting names still read, new ones written), `ReferenceNewsletter` (see below), `Stats` (statistics page, CSV, report settings), `LogRotation` (feeds in error read from the rotated logs), `SignIn` (sign-in page, sessions). Without the requirements they are skipped, with the reason in the report.
  - Exactly **Pester 6.3.0** (`Install-PSResource -Name Pester -Version 6.3.0 -Scope CurrentUser -TrustRepository`; in the `test` stage of `docker/worker.Dockerfile` only: the production worker image has no test tool, and the CI checks it), the same version in `tests/Invoke-Tests.ps1`, `docker/worker.Dockerfile` and the CI. Rules for a `*.Tests.ps1` file:
  - **`Should-*` assertions only** (`Should-Be`, `Should-BeString`, `Should-Throw`…): the old `Should -Be` syntax is disabled (`Should.DisableV5`) and fails.
  - Load the helpers in `BeforeAll { . "$PSScriptRoot/../helpers/TestHelpers.ps1" }`, and in `BeforeDiscovery` too when a `-Skip` condition needs them. Code outside `BeforeAll`/`It` runs at discovery only.
  - Functions of a script: `. (Get-ScriptFunction 'Invoke-NewsletterGeneration.ps1' 'Name1', 'Name2')` in `BeforeAll` (taken from the syntax tree; the script never runs).
  - Test doubles: a function of the same name (`Write-Log`, `Invoke-RestMethod`, `Invoke-LLMCall`…) defined in the `BeforeAll` of a `Describe`/`Context` replaces the real one for the code called from that block only. State shared between blocks lives in `$script:` variables.
  - Files that must outlive a block go in a folder of your own (removed in `AfterAll`): Pester empties `$TestDrive` at the end of each `Describe`/`Context`.
  - Interface tests: `Start-MosaicUi` / `Stop-MosaicUi` (real uvicorn; `-Environment` gives variables to the server only, never to the test session, which all test files share; the new release check is off unless `-Environment` sets `UPDATE_CHECK`), `Invoke-MosaicUi` (never follows redirects), `Send-RawHttp` (paths sent byte for byte), `Start-MockLlmServer`; `PYTHON` names the Python that has the interface requirements (default `python3`); skip with `-Skip:$skipUi -Because '…'` where `$skipUi = -not (Test-UiRequirement) -and -not (Test-UiRequired)`.
  - **Reference newsletter** (`ReferenceNewsletter`, helper `tests/helpers/ReferenceNewsletter.ps1`, data in `tests/fixtures/reference/`): the whole generation on frozen data with no network (feeds served by the fake LLM server, a cached YouTube channel, the same LLM answer for every call), compared with `expected.html`, `expected.md` and `expected-prompts.txt` after dates, times, durations and the version are replaced by placeholders. Moving or renaming code must leave them unchanged. A change meant to alter the newsletter or a prompt rewrites them: `$env:MOSAIC_UPDATE_REFERENCE = '1'`, run the file, review and commit the diff with the change.
  - Report: JUnit (`test-results/`, not versioned); in GitHub Actions, a summary table on the page of the run.
  - Browser regression tests: `python tests/browser/run_tests.py` runs every script in `tests/browser/` exactly once (Playwright + Chromium, local fake responses and temporary data). CI installs Playwright 1.58.0 and Chromium before this command.
- **A real run without e-mail**: `-MockAI` or `-TestMode` (see the README, *Testing without sending e-mail*).
- Continuous integration (`.github/workflows/ci.yml`) runs on every push: PowerShell syntax, Python syntax, the Pester unit and interface tests (JUnit reports kept as artifacts, summary on the page of the run), the Docker builds on x64 and arm64 (expected PowerShell version, worker started, no Pester in the production worker image; the unit tests run in its test image) and a secret scan (gitleaks).

## Localisation

Where the texts live and how to add a language: README, *Languages*. Rules for the code:

| Layer | Rule |
|-------|------|
| Newsletter texts (`i18n/newsletter.<lang>.json`, loaded by `lib/Mosaic.I18n.ps1`) | Flat keys, .NET `{0}` placeholders. `en` is the base, other languages overlay it. Use `Tr 'key' args…` for every visible text |
| Prompts (`prompts/<lang>/`) | `Get-PromptPath` falls back to `prompts/en/`. Keep the JSON keys identical in every language (invariant 7) |
| Language name sent to the LLM | `Get-LanguageName`: `llm.language_name` of the loaded strings, else the English culture name (`Russian`). A strings file without its own `prompts/<lang>/` (de, es, it, pt, ru, zh) keeps the `llm.*` keys in English and sets `llm.language_name` to the English name (`German`): the base file would otherwise answer `English` |
| Admin interface (`ui/i18n.py`, `ui/locales/fr.json`) | English text is the key: `{{ _("Save") }}` in templates, `t(request, "…")` in the Python code. Add every new English string to `fr.json`. JS strings: `{{ _("…")|tojson }}` |

- The profile `language` drives the newsletter strings, the prompts and the geocoding language. Strings are reloaded for each user (`Import-MosaicString`).
- Category emoji and colour come from `feeds.json` (`emoji`, `color`); without a colour, `Get-CategoryMeta` picks a stable colour from a palette.

## Two LLM passes and variants

The **two-pass** design (scoring, then summaries and highlights; see the README, *Two LLM passes*) is intentional and must be kept. The global providers and models come from `.env`; per-user overrides use the `or_*` fields of `profile.json`.

Variants, computed by `Get-ModelVariant`, highest priority first:

1. **Per-user override** (`or_provider` = `openrouter`|`openai`, `or_scoring_model`, `or_summaries_model`), only when `or_enabled=true`
   - `or_mode=replace` (default) → 1 newsletter with the override models
   - `or_mode=compare` → 2 newsletters (override + global models; variants named `<provider>` and `local`)
2. **`compare_variants`** (advanced, set by hand in `profile.json`) → N newsletters
3. **Default** → 1 newsletter with the global providers/models of `.env`

What one pass sends to the LLM comes from **`Resolve-PassModel -Profile -Pass Scoring|Summary [-Variant]`** only: provider and model of the variant (without `-Variant`, the reader's main one), reasoning (`Get-EffectiveThink`: profile `think_*`, else `OLLAMA_THINK_*`) and context window (`OLLAMA_NUM_CTX_*`), both sent to Ollama only. Scoring, summaries, highlights and the Sunday editorial take it (`-PassModel`); do not pick a model, a reasoning setting or a context size anywhere else.

## Pipeline (`Invoke-NewsletterGeneration.ps1`)

For each user, in this order:

1. **RSS/YouTube collection** — `Read-FeedCategory` calls `Get-FeedItem` for each feed, XML read by `ConvertFrom-FeedXml` (a bare `&` is escaped and the feed read again). Reads `feeds.json` + the profile's `feed_overrides`. Last `HOURS_BACK` hours, at most `MAX_PER_FEED` per feed. In a feed of releases (`…/releases.atom`), `Select-LatestDailyRelease` keeps one version per branch (7.6.x) and per day, the latest (issue #10). A feed that failed for a passing reason (`Test-PassingFeedError`: timeout, no connection, 408, 425, 429, 5xx) is asked again once, after the others and at least 10 s later; five failures in a row end these second tries. A failure logs `Fetch error [RSS|YouTube] <name>: <reason>` once, after the last try (the UI parses this line to flag broken feeds). Each feed attempted is recorded (`$sourceResults`: URL, type, category, failed) for the source counts of the footer and the report (issue #27); a YouTube feed served from the fallback cache counts as read.
2. **De-duplication** — `Get-UserSeenUrl`. Reads the article memory of the reader (table `seen` of the state database), 7-day window. The URL is the identity key. Then `Merge-DuplicateItem` keeps an item reached through several of the reader's categories (same normalised URL, see `ConvertTo-NormalizedUrl`; YouTube video id) **once**, in its first category, with every category it was found in as `Candidates` (issue #6).
   **Source languages** (issue #11): `Get-FeedItem` gives each item a `Language` (`Get-FeedLanguage`: the feed's `language` in `feeds.json`, else RSS `<language>` / Atom `xml:lang`; `auto` = unknown). With `source_languages` in the profile (`Get-SourceLanguageFilter`), `Select-ItemByLanguage` drops items of another known language before scoring, then, with `-Final` after scoring, applies the language the model gave to the unknown ones and `include_unknown_language`. The model only names the language; the code drops.
3. **Articles vs YouTube videos** — split by a regex on the URL.
4. **Scoring** — `Invoke-LLMCall` with `provider=ollama|openai|openrouter` (`openai` and `openrouter` share the `/chat/completions` code). Returns `{ "scores": { "C01": 8, ... } }`. All articles and videos are scored, in even batches of `SCORING_BATCH_SIZE` at most (issue #50: a small model gives nearly the same low score to everything in a long list; `0` = one call): `Invoke-LlmScoring` splits (`Split-ScoringBatch`) and merges, `Invoke-LlmScoringBatch` makes the calls of one batch. A batch without a usable score or in error leaves the others (`Partial`); two batches in error in a row stop the scoring. The answer is constrained by a JSON schema (`New-ScoringSchema`: every key required, integers 1-10; Ollama `format`, `response_format` on OpenAI-compatible servers, dropped for the run by a server that refuses it with 400/422; `SCORING_STRUCTURED_OUTPUT=false` turns it off). Unambiguous entries are recovered from a malformed `scores` object, and items left without a score are asked again alone at temperature 0.1; an answer with no usable score at all (empty, not JSON, cut before the first score) makes the whole batch run again at temperature 0.1 (issue #28). Both kinds share one total of `SCORING_RETRIES` new attempts per batch (default 1); an exception (timeout, server down) is not retried and a failed retry keeps the scores received. `$script:LastScoringFailure` keeps the reason. A value that is not an integer from 1 to 10 counts as missing for that item only (`ConvertTo-ScoreValue`). The result status is `Complete` when the initial strict answer covered every item, `Complete after retry` when recovery or the retry ended with every item scored, `Partial` otherwise (the report adds the counts, `Partial (157/160)`), and the pipeline reports `Missing` when no score is usable. The category and language of a retried item may come from the retry answer, never over the first one. An item with several `Candidates` is listed with them (`CATEGORIES:` line) and `{{CATEGORY_RULE}}` asks for a `"categories": { "C05": "<label>" }` object; `Resolve-ChosenCategory` keeps only answers among the candidates and `Set-ChosenCategory` moves the item, per model variant. A missing or invalid answer leaves it in its first candidate. Items of unknown language, when the reader chose source languages, get a `LANGUAGE: ?` line (`Build-ArticleIndex -MarkUnknownLanguage`) and `{{LANGUAGE_RULE}}` asks for a `"languages": { "C07": "de" }` object, read by `Resolve-DetectedLanguage` (a prompt without the placeholder gets the rule at its end). The scoring report shows `found in A, B → B` and the scoring status.
5. **Score filter** — keeps score ≥ `score_threshold`. With fewer than `min_articles_kept`, adds the next best and logs a WARN `Scores < 7 accepted…`. Videos (`Select-TopVideo`) follow the same threshold, with no padding: an unscored video is left out; only when scoring failed entirely are the most recent videos kept.
6. **`max_per_cat` cap** — sorts by score DESC then date DESC, keeps N per category. **The final selection is made HERE, in PowerShell, not by the LLM.**
7. **Summaries** — `Invoke-LLMCall` in batches of `SUMMARY_BATCH_SIZE`. The LLM gets the ALREADY filtered list and must summarise EACH article. `SUMMARY_RETRIES` new attempts per batch at most (default 2): the missing articles only (an empty summary is a missing one), or the same list after an unusable answer.
   **Highlights** — `Select-TopStory` picks the top articles in PowerShell, `Invoke-LlmHighlight` writes one sentence per article. `HIGHLIGHTS_RETRIES` new attempts at most (default 1, issues #30 and #50): the whole call again after an empty or unreadable answer, or, when fewer sentences than articles come back, the articles left without a sentence only (the sentences received are taken as those of the first articles, as the prompt asks for the same order).
8. **HTML** — `Build-NewsletterHtml`, iterating over `$filteredArticles`. The footer starts with one line per kind of source (issue #27), built by `New-NewsletterSourceStat` for each variant: `📰 <feeds> · <new articles> · <kept>` and `▶️ <channels> · <new videos> · <kept>`. Feeds and channels are those of the reader's active categories and `feed_overrides`, once per URL, failures shown only when non-zero; *new* items are those sent to scoring (after de-duplication and the already-seen filter); the YouTube line is left out when the reader has no channel. The timing line below holds the durations only.
9. **Markdown archive** — `Save-MarkdownArchive`. Regexes with inline `(?si)` (invariant 3).
10. **Delivery, then mark as seen** — `Complete-Delivery` sends the newsletter (`Send-Newsletter`, or archives it when no e-mail is configured), records `sent` / `archived` / `failed` (table `delivery`), and only then calls `Save-UserSeenUrl` (issue #16). A failed sending remembers nothing: the articles stay eligible for "Generate now" or the next run. In compare mode they are remembered once, by the first variant delivered. Accepted windows: an e-mail accepted by the server but reported as failed (timeout), or a crash between sending and remembering, can send the same articles again — a duplicate, never a silent loss.
11. **E-mail transport** — `Send-Newsletter` → `lib/Mosaic.Mail.ps1` (direct SMTP when `SMTP_HOST` is set, else msmtp with `MSMTP_ACCOUNT` or the default account). Data passes through environment variables (`MOSAIC_HTML_FILE`, `MOSAIC_MAIL_FROM`, …) to avoid injection. Every e-mail (newsletter, digest, alert, report) goes through `Send-HtmlMail`, which reads the sender in the settings it is given and tries again after a temporary failure only (3 attempts, 30 then 60 s, same `Message-ID`).
12. **Scoring report** — `Save-ScoringReport` in `users/<n>/reports/` (non-blocking), with `Complete`, `Complete after retry`, `Partial (scored/expected)` or `Missing` scoring status, and the same source counts as the footer (`-SourceStat`). A `Missing` or `Partial` scoring is said at the top, with the reason and what the newsletter got instead.
13. **Scoring problems, administrator only** (issue #28) — after the variants, `Save-ScoringOutcome` records the outcome of each variant (table `scoring_outcome`, the latest newsletter only), which the dashboard shows for today and yesterday (`ui/core.py` › `scoring_problems`), and `Send-ScoringAlert` sends ONE e-mail per newsletter to `ADMIN_EMAIL` when a variant is `Missing` or `Partial`, in the administrator language (`UI_LANGUAGE`). Never in `-MockAI` (and no e-mail in `-TestMode`), never fatal, **never anything in a subscriber's newsletter**. `ADMIN_EMAIL` is set in Settings › E-mails; the first subscriber created fills it in when it is empty.
14. **Run record** (issue #29) — each variant leaves one record in the table `newsletter_runs` (`New-RunRecord`, `Save-RunRecord`, `lib/Mosaic.RunHistory.ps1`): counts, sizes, the time of each phase and one summary per LLM pass, built from `$script:LlmCallLog`, which `Invoke-LLMCall` fills (pass tag `$script:LlmPass`, tokens, generation time, failures) and from Ollama `/api/version`, `/api/show`, `/api/tags` (cached) and `/api/ps` (right after each call, while the model is loaded), never fatal. To explain a change of speed, a pass also holds the threads in force (`num_thread_source`: `setting`, `model` or `server`), the times of loading, prompt and writing, the processor heat (`Get-CpuHeat`) and `calls_detail`; the record holds the worker machine (`environment`, `Get-RunEnvironment`: never a host name nor an address). Older records lack these fields: readers of the records must accept a missing one. A failed sending records `failed` before the error goes up; a run with nothing to send records `skipped`. **Counts only: never a title, a feed name or a URL** (the reference newsletter test checks it). Never in `-MockAI`; never fatal. `RUN_HISTORY_DAYS` prunes old records. The Statistics page (`ui/routers/stats.py`) and the administrator report read them. Both name a model with the same rules (`Get-ModelDisplayName`, `model_name`): readable name, size on disk, reasoning setting really sent; change the two together.

## Critical invariants (do NOT break)

### 1. The summaries LLM does NOT select

`summaries.txt` tells the LLM that the list is ALREADY filtered and that it must write EXACTLY `{{ARTICLE_COUNT}}` summaries, one per article. Selection happens in PowerShell only.

**Why**: when the prompt let the LLM select, it silently dropped up to 37% of the articles. Do NOT reintroduce selection in this prompt, in any language.

### 2. Post-LLM check

After parsing the summaries JSON, the code computes the missing keys. An answer that is not valid JSON is first read again entry by entry (`Read-SummaryAnswer`: bare double quotes inside a summary, final brace forgotten); the summaries it cannot recover are missing ones. Do NOT give the summaries a JSON schema like the scoring: it ends the summary at the first bare quote, and the newsletter gets a text cut in the middle without any error. If any and attempts remain (`SUMMARY_RETRIES`): targeted retry on the missing articles. Required log: `Summaries received: X/Y`.

### 3. HTML→Markdown regexes use inline `(?si)`

In `Save-MarkdownArchive`, EVERY pattern starts with `(?si)`. Passing `'IgnoreCase,Singleline'` as the 4th argument of `[regex]::Replace()` does NOT apply Singleline (this bug once truncated the archives). A replacement that uses a group goes in single quotes (`'$1'`): in double quotes PowerShell expands `$1` itself, an empty variable, and the text is lost (issue #24). Tests: `tests/unit/MarkdownArchive.Tests.ps1`.

### 4. Categories are off by default

A category is active ONLY when listed in `profile.categories`. `null` = no active category (not "all").

### 5. Per-user lock

`.locks/<username>.lock` (1-hour timeout). If a manual test crashed, check `<root>/.locks/`.

### 6. Tides — time computed from the index

`ConvertFrom-Json` turns ISO `+02:00` timestamps into UTC `[DateTime]`: the time zone is lost. In `Get-LocalExtremum`, times come from the index: `data[i]` = local midnight + `i×10 min` (the API is called with `from=T00:00&step=10&tz=Europe/Paris`). Formula: `'{0:D2}:{1:D2}' -f [int][math]::Floor($i*10/60), ($i*10%60)`. Do not use `[int]()` alone (it rounds) nor `[datetime]$_.time` (it loses the time zone).

### 7. Prompt JSON keys

The prompts of every language ask for the same JSON keys (`scores`, `summaries`, `highlights`) and the article index labels come from the strings (`llm.idx.*`). Translating a prompt must not translate these keys. The code also reads `resumes` and `faits`, the keys of the prompts before issue #19, so a prompt customised then keeps working.

### 8. Subscriber paths come from `_resolve_user_dir()` only

A subscriber name from a URL, a form, a trigger file or `-User` never goes into a path as is. In the UI, every route gets the folder name from `_resolve_user_dir()`: it returns only an existing folder directly inside `users/` (name matching `USER_DIR_RE`, `[A-Za-z0-9_-]{1,64}`, not a symbolic link, holding `profile.json`) and answers 404 otherwise, before any file is touched. `shutil.rmtree` and `rename` check `_confined()` again just before acting. The scheduler queues a trigger only for an existing `users/<name>/profile.json` with the same name rule; both generators validate `-User` with the same pattern. New folder names come from `user_dirname()` and must match `USER_DIR_RE`.

**Why**: a name used unchecked in a path could reach files outside `users/`. Tests: `tests/integration/PathSafety.Tests.ps1`.

### 9. Configuration files are written atomically; state data go through the state database

Every JSON file shared by the interface and the worker is replaced in one move: Python `storage.write_text_atomic` / `write_json_atomic` (`ui/storage.py`), PowerShell `Write-TextAtomic` (`lib/Mosaic.Storage.ps1`). Never `write_text`, `Out-File` or `Set-Content` on these files. A damaged configuration file (`feeds.json`, `profile.json`) is never read as empty and overwritten: the interface reports it with `storage.DamagedFileError` and leaves it as it is. Writes of the interface go one at a time (middleware `one_write_at_a_time`, apart from the checks that only call a server), and "clear today's memory" waits for the subscriber's generation (409).

State data (article memory, delivery statuses, digest cache, scheduler queue, scoring outcome) are **never** JSON files any more: they live in `state/mosaic.db` (`MOSAIC_DB` moves it, for the tests), in WAL mode, each write one `BEGIN IMMEDIATE` transaction (`ui/state_db.py`). An old JSON state file is imported the first time its data is asked for (and by `import-all` when the worker starts), then renamed `<name>.json.migrated`; a damaged one is set aside as `<name>.corrupt-<time>` and reported at ERROR, never imported as empty. New state data get a table (a migration step), not a file.

**Why**: a file rewritten in place is empty or cut if the container stops during the write, and two writes that read-modify-write the same file erase each other (issues #15, #22).

### 10. No resource from another server, no page waiting for the Internet

A page of the interface or a newsletter loads no script, style sheet, font or image from another host (issue #61): files of other projects go in `ui/static/`, a small image of the newsletter is written in its HTML as a `data:` image, which `Send-HtmlMail` turns into an inline part of the e-mail (Gmail shows neither inline SVG nor `data:` images, and a text character changes with the fonts of the phone). Exceptions: the optional tracking pixel and the thumbnails of the Sunday digest (`i.ytimg.com`). In the interface, a request made to display a page goes through `net.within` or `net.together`; feeds are downloaded with httpx (`_fetch_feed`), never by `feedparser.parse(url)`, which has no time limit and stops every page. Tests: `tests/unit/LocalResources.Tests.ps1`, `tests/integration/Offline.Tests.ps1`, `tests/browser/test_offline_pages.py`.

## UI (FastAPI + Jinja2, Docker)

The pages as the administrator sees them: README, *Admin interface*. Implementation:

- **Volume**: `MOSAIC_DIR` → `/data` in the container. The Python code is in the image → **Docker rebuild after any change under `ui/`**.
- **Settings**: one `.env` at the root of the Mosaic folder (`/data/.env`), read and written through `ui/settings_store.py` at each use (no restart). Every write replaces it with a private file (`0600`), whatever its previous mode (issue #17). A key that `.env` leaves empty falls back to the container environment (and an optional `ui/.env` in compose). Writes keep comments and order and reuse a commented `# KEY=` line.
- **Auth**: a session (cookie `mosaic_session`, opened by `/login`) or HTTP Basic credentials (scripts, tests), both checked by `web.verify`. Sessions (`ui/sessions.py`): random token, only its hash kept in the state database (kv `ui.sessions`), tied to the current credentials (any change of user name or password ends them), 30 days without a visit with *Stay signed in*, else 24 hours and a cookie without date. Without either, a page (`Accept: text/html`) goes to `/login?next=`, a form sent too late comes back with `unsaved=1`, the script of a page (it has a `Referer`) gets 401 without challenge (a Basic challenge would open the password window of the browser), any other script 401 with one. Tests: `tests/integration/SignIn.Tests.ps1`, `tests/browser/test_sign_in.py`. Credentials: `UI_USERNAME` + `UI_PASSWORD_HASH` (PBKDF2, `pbkdf2_sha256:<iter>:<salt>:<hex>`, ":" because compose reads `$` in `.env`); `UI_PASSWORD_FILE` (password or hash in a file, Docker secret) and a plain `UI_PASSWORD` still work (`settings_store.password_mode()`: hash > file > plain > none). No account: `verify` sends every GET to `/welcome` (no auth), where the first visitor creates it, only within `FIRST_RUN_WINDOW_MINUTES` (30, float, 0 = no limit) of the process start; POSTs get 403. Any non-GET request whose `Origin`/`Referer` names another host than `Host` (or `X-Forwarded-Host`) gets 403 (`same_origin_writes` middleware: cross-site forms). `ui/manage.py`: `set-password` (rescue, `--stdin`), `hash-password` (unattended installs).
- **Setup wizard**: `/setup/1..6` (language, AI engine, e-mails, feeds, subscriber, summary; the account is created before, on `/welcome`), shown while `setup_pending()` (no account, or `SETUP_COMPLETED` not true and no subscriber). Its forms are the macros of `templates/_settings_forms.html`, also used by the Settings tabs General / AI settings / E-mails / Security (classic `nav-tabs`); they post to `/settings/general|security|ai-engine|mail` with a `next` field. Test buttons send the typed values (nothing saved): `POST /settings/test-server` (address/key → models of the server), `/settings/test-llm` (one model), `/settings/test-mail`; `GET /settings/ollama-pull/size` (download size from the Ollama registry manifest, `OLLAMA_REGISTRY_URL` for the tests) then `POST /settings/ollama-pull` + `GET /settings/ollama-pull/status` install a model (Ollama `/api/pull` in a thread, progress polled). The ★ marks only the exact recommended names (`MODEL_RECO`): QAT variants measured worse in fast mode, the form warns when one is chosen with it. Tests: `tests/integration/Setup.Tests.ps1`.
- **Subscriber page** (`/users/<dir>`): one form posted to `POST /users/<dir>` (description included as `profile_description`; `then=generate` saves then drops the trigger file). Cards: description (`forms.description_help`: tips + examples, also on `/users/new` and wizard step 5), delivery, categories, content, folded advanced (`#userAdvanced`: other models `or_*` with an "active" badge, article memory), follow-up. `POST /users/<dir>/description` is kept for scripts. The description is limited to `config.PROFILE_DESCRIPTION_MAX`, checked by the page and the server.
- **Settings page**: AI settings = server (`ai_form`), model and fast mode of each pass (`/settings/models`, `fast_fields`), thresholds, and a folded « Advanced settings » block: context sizes (`/settings/context`, warns when `0` is set on a model whose Modelfile has no `num_ctx`, via Ollama `/api/show`), points added to the scores (`/settings/score-offset`, `SCORE_OFFSET`; `llm_admin.fast_mode_updates` touches it only when the fast mode of the scoring changes), batch size of the scoring and new attempts of each pass (`/settings/calls`, limits in `config.LLM_CALL_LIMITS`, the same as `Import-LlmSetting`; advice by model size, `llm_admin.model_size_class`) and prompts per language. Anchors `#models`, `#thresholds`, `#context`, `#offset`, `#calls`, `#scoring`… open the right tab and section. `/settings?plang=<lang>` edits `prompts/<lang>/*.txt`; `POST /settings/prompt/{scoring|summaries|highlights}` only accepts known kinds and existing language folders.
- **Delivery status**: the generator records `sent` / `archived` / `failed` per day (`-digest` for the digest) in the table `delivery` of the state database (`core.delivery_status`). Without e-mail settings (`Test-MailConfigured` in `lib/Mosaic.Mail.ps1`: no `SMTP_HOST`, no msmtp account) the newsletter is archived only, the run does not fail. The dashboard and the subscriber page link the latest archive (📖, shown inline by `/users/<dir>/archives/<date>.html`) with a "not sent" badge.
- **Subscriber folder**: `user_dirname()` (lower case, accents removed, `_` for spaces). Every route resolves it with `_resolve_user_dir()` (invariant 8). `POST /users/<dir>/rename` moves `users/` and `archives/` (refused while a job of that subscriber is queued or running); the generator archives under the folder name too.
- **Language**: `mosaic_lang` cookie set by `/lang/<code>` (no sign-in, so it works on `/welcome`), else `UI_LANGUAGE`, else (while it is empty) the browser `Accept-Language`, else English.

## Docker install (`docker-compose.yml`)

- `ui` (FastAPI, `ui/Dockerfile`): repository mounted on `/data`; `worker` (`docker/worker.Dockerfile`: Ubuntu 24.04, PowerShell 7.6 LTS at a fixed version, taken from its GitHub release and checked by SHA-256, x64 and arm64, see the comment at the top of the file to update it; Python 3 for direct SMTP and the state database): repository mounted on `/opt/mosaic`, runs `tools/Start-MosaicWorker.ps1` (scheduler every minute, YouTube cache at `YT_CACHE_REFRESH_UTC`, log rotation after each pass and archive retention once a day, issue #25); `ollama` only with `--profile ollama`; `worker-test` (stage `test` of the same Dockerfile: the worker image plus Pester) only with `--profile test` or `docker compose run`, for the tests. The default `worker` image is the last stage, `runtime`, without Pester.
- Shared log in the `logs` volume (`MOSAIC_LOG_FILE=/var/log/mosaic/newsletter.log`); every script and the interface honour `MOSAIC_LOG_FILE`.
- The scheduler starts `pwsh` itself (`PWSH`), so "Generate now" works through the worker: the interface only writes the trigger file.
- Demo: `tools/Invoke-Demo.ps1` (temporary `demo-<lang>` reader, `-MockAI`, HTML in `demo/` via `MOSAIC_TEST_OUTPUT_DIR`).

## YouTube feeds (cache)

- YouTube answers `404` on its RSS feeds at some hours (mostly ~03:00-06:45 UTC): without protection, night newsletters have no videos.
- `lib/Mosaic.YouTube.ps1` (functions, dot-sourced) caches each feed in `cache/youtube/<channel_id>.xml`; `Update-YoutubeCache.ps1` refreshes the whole cache (several passes on failures) and must run **during the day**: the worker runs it at `YT_CACHE_REFRESH_UTC`.
- At generation time: a cache newer than `YT_CACHE_PREFER_HOURS` is used without a request; otherwise a direct request with retries (circuit breaker after 5 failed feeds in a row), then a fallback cache younger than `YT_CACHE_MAX_HOURS`. The log shows `[YouTube] feeds: N from cache, N live, N from the fallback cache, N failed`.

## Scheduler

- `tools/Invoke-MosaicScheduler.ps1` (PowerShell) runs one pass every minute: in the worker loop (dot-sourced once, `Invoke-SchedulerTick`), with `MOSAIC_DIR` and `MOSAIC_TIMEZONE`.
- Start of a scheduled generation (`Get-GenerationPlan`, pure): the newsletter is ready 5 min before `delivery_time`. The time it takes is the longest of the last 2 generations of the subscriber (`state_db.run_durations`, 180 min at most; every variant of a run counted; dry runs and newsletters without content left out), 20 min without history. Generations run one at a time, so the plan goes from the last delivery back to the first: two deliveries at the same time start one after the other, both on time. Never before midnight of the delivery day (the archive, the article memory and the week of the digest take the date of the run). The newsletter is sent as soon as it is ready. The digest uses the same time, because it may fall back to the regular newsletter.
- Time shown while the feeds of a subscriber are chosen (`state_db.run_costs`, `updateTotal` in `user.html`): for display only, the scheduler does not use it. Each of the last 7 generations made with the same models gives a fixed part and a part per feed (scoring and summaries); the page shows the shortest and the longest of them for the number of feeds ticked. Fewer than 3: completed with the other subscribers, else no time. Keep it a range: the time follows the articles of the day, known only once the feeds are read.
- One scheduled newsletter per subscriber and **delivery day**, recorded in the queue state (`scheduled`: subscriber → day) in the same write as the job. A start missed (worker stopped) is caught up until the delivery time, not after. A failed or interrupted generation is not tried again. A disabled subscriber is left out.
- The interface announces the same times (`cron_utils.calc_start_time`, `core.run_minutes`, `core.ready_in_minutes`); margin and default time are written in both places, a test compares them.
- Administrator report (issue #29): each pass also calls `Invoke-RunReportTick` (`lib/Mosaic.RunHistory.ps1`): with `RUN_REPORT` on, on a day of `RUN_REPORT_DAYS` at `RUN_REPORT_TIME`, it sends one e-mail to `ADMIN_EMAIL` with the records since the previous report day (`Get-RunReportWindow`, `New-RunReportMessage`). `Get-ModelSlowdown` compares the speed of each model, pass and mode with the 7 days before the period (25 %, thresholds at the top of the function) and names what changed. The key `run_report.last_slot` of the table `kv` is written before sending: once per slot, even after a restart. A failed sending (logged at WARN) puts the key back and is tried again by the passes made 3 and 6 minutes later (`$script:ReportAttemptMinutes`), with one short attempt each: a pass must never wait, the scheduler would miss the start time of a newsletter. The sender is `$script:ReportSender` (tests), else `Send-HtmlMail` (tested for real against `tests/helpers/MockSmtpServer.ps1`, `tests/unit/Mail.Tests.ps1`). Golden files: `tests/fixtures/run-report/` (`MOSAIC_UPDATE_REFERENCE=1` rewrites them).
- Profile `frequency` (case-insensitive; any other value = `daily`):
  - `daily`: regular newsletter Monday to Saturday; **on Sunday, the digest only** (`Invoke-DigestGeneration.ps1`), at the usual `delivery_time`. If the digest cannot be built or sent, it falls back to the regular newsletter.
  - The digest never scores: each daily run adds to the week's digest cache (table `digest_cache`) the articles it sent at or above the reader's `score_threshold` (not the articles added to reach `min_articles_kept`) and the videos it sent (`"kind": "video"`), with their score and summary (`Save-DigestCache`; field `summary`, read from `resume` in a cache written before issue #19). The only LLM call of the digest is the optional editorial.
  - Order of the categories: `category_order` of the profile (set by dragging them on the subscriber page, which holds the followed categories only), for the newsletter and the digest; empty = the order of `feeds.json`, or the best score first in the digest.
  - `weekly`: regular newsletter on `weekly_day` only (0 = Monday … 6 = Sunday), **never a digest**.
- Global queue (one generation at a time, never interrupted) to avoid Ollama contention. Order: the requests of "Generate now" as they were made (`manual`), then the earliest delivery (`due`); a request for a newsletter already waiting moves it to the front; state in the state database (key `scheduler.queue` of the table `kv`), written by the scheduler only, read by the interface at any time (`core.queue_state`). After the digest is sent, its week is kept as `users/<n>/digest_archives/digest_week_<week>_<year>.json` (read again by a preview with `-CacheOverride`) and removed from the database.
- Running jobs are found in `/proc` by their exact command line (`Invoke-NewsletterGeneration.ps1 -User <dirname>`, exact user name); generations are started detached through `/bin/sh`, output appended to `MOSAIC_LOG_FILE`.
- Tests: `tests/unit/Scheduler.Tests.ps1` (clock injected with `-Now`, launcher replaced through `$script:JobLauncher`).

## Open tracking (pixel)

```
HTML e-mail → <img src="https://mosaic-track.<account>.workers.dev/t/{token}">
                  ↓ (when the e-mail is opened)
     Cloudflare Worker → KV namespace
                  ↓
     UI /tracking → reads KV through the Cloudflare API → calendar heatmap
```

**Token**: `base64url("{username}:{date}")` (unsigned). **KV key**: `{username}:{date}` (e.g. `alice:2026-06-23`). Variables (`TRACKING_URL`, `CF_*`): README, `.env` table.

## Known pitfalls

- **Short context** truncates long prompts → failed scoring or summaries. Ollama's own default is far too small: keep `OLLAMA_NUM_CTX_*` or a Modelfile with a large `num_ctx`.
- **Draft model on a processor**: the public `gemma4` models contain a draft model (speculative decoding) that made writing 1.3 to 2.8 times slower without a graphics card. `Test-DraftModelOff` sends `draft_num_predict: 0` in that case only (`OLLAMA_DRAFT` forces it). A change of this option makes Ollama load the model again: always send the same value.
- **Two models in memory**: Ollama keeps a model 5 minutes after its last call. `Clear-ScoringModel` unloads the scoring model before the summaries when they use another one.
- **Broken LLM JSON**: `SUMMARY_RETRIES` new attempts (temperature 0.3, then 0.1 + strict prompt for the last one). Title-only fallback after that.
- **RSS feed in 404**: shown in the UI with a ⚠ badge. No automatic removal — admin decision.
- **`[int](x/60)` rounds**: for an integer division in PowerShell, use `[int][math]::Floor(x/60)`.
- **`"$var:"` in a PowerShell string** is read as a scope qualifier: write `"${var}:"`.
- **Stale lock**: if a manual generation crashed, check `<root>/.locks/`.
- **The shared log is renamed, never copied and emptied** (issue #25): every writer opens it for each line, so a line written during a rotation lands in `newsletter.log.1`. A process that kept the log open (`>>` of a whole generation) goes on writing into the renamed file until it ends. Code that looks for something in the log over a period (feed health) reads `newsletter.log.N` too.

## File map

| Path | Role |
|------|------|
| `Invoke-NewsletterGeneration.ps1` | Main pipeline: settings, log, profile, then the steps below; the functions are in `lib/` |
| `Invoke-DigestGeneration.ps1` | Sunday weekly digest (issue #7): `Select-DigestContent` (top stories, rest by category, videos), editorial (`Invoke-DigestEditorial`, optional), `Get-DigestHtml` (size guard) |
| `lib/Mosaic.Feeds.ps1` | Collection (`Get-FeedItem`), source languages, URL normalisation, items in several categories (`Merge-DuplicateItem`), memory of the articles sent (`Get-`/`Save-UserSeenUrl`). Dot-sourced by the main script; functions only, settings read from the loading script when they run |
| `lib/Mosaic.Selection.ps1` | What the code decides (invariant 1): articles of the reader (`Get-UserArticle`), category and language chosen at scoring, threshold and padding (`Select-ArticleByScore`), videos (`Select-TopVideo`), top stories (`Select-TopStory`) |
| `lib/Mosaic.Scoring.ps1` | LLM passes: article index (`Build-ArticleIndex`), scoring (`Invoke-LlmScoring`), summaries of the selected list (`Invoke-LlmSummary`, invariants 1 and 2; `Read-SummaryAnswer` repairs an invalid answer), highlights (`Invoke-LlmHighlight`), scoring report, model names of the footer (`Get-ModelLabel`, `Get-ModelFooterText`) |
| `lib/Mosaic.Render.ps1` | HTML of the newsletter (`Build-NewsletterHtml`), source counts of the footer and the report (`New-NewsletterSourceStat`, `Get-NewsletterSourceStatText`), Markdown archive (`Save-MarkdownArchive`, invariant 3), tracking pixel, text helpers (`ConvertTo-HtmlEncoded`, `Remove-HtmlTag`, `Format-Elapsed`) |
| `lib/Mosaic.DailyInfo.ps1` | Optional block at the top of the newsletter (`Build-DailyInfoBlock`): weather (Open-Meteo), moon phase, name day (`Get-NameDay`), tides (`Get-TideData`, invariant 6) |
| `lib/Mosaic.Delivery.ps1` | Sending and delivery status (`Complete-Delivery`, `Send-Newsletter`, issue #16), digest cache (`Save-DigestCache`) |
| `lib/Mosaic.Llm.ps1` | LLM access shared by the newsletter and the digest: `Import-LlmSetting` (model settings of `.env`), `Invoke-LLMCall`, `Get-ModelVariant`, `Resolve-PassModel` (provider, model, reasoning and context of one pass), `Get-EffectiveThink` |
| `lib/Mosaic.I18n.ps1` | Newsletter strings, language names, prompt lookup, category meta |
| `lib/Mosaic.Mail.ps1` | E-mail sending (`Send-HtmlMail`: direct SMTP or msmtp), delivery status (`Save-DeliveryStatus`) |
| `lib/Mosaic.State.ps1`, `ui/state_db.py` | State database (issue #22): schema, migrations, import of the old JSON files, every read and write of state data; the worker calls the Python module as a command (`Invoke-StateDb`) |
| `lib/Mosaic.Alert.ps1` | What the administrator only is told (issue #28): last scoring outcome for the dashboard (`Save-ScoringOutcome`), alert e-mail to `ADMIN_EMAIL` (`Send-ScoringAlert`) |
| `lib/Mosaic.RunHistory.ps1` | Run history and administrator report (issue #29): LLM pass summaries (`Get-LlmPassSummary`, model details from Ollama), `New-RunRecord` / `Save-RunRecord`, report window, message and sending (`Invoke-RunReportTick`) |
| `lib/Mosaic.Storage.ps1` | `Write-TextAtomic`: atomic writes of the configuration files (invariant 9); log rotation and archive retention (issue #25: `Get-RotationSetting`, `Invoke-LogRotation`, `Remove-OldArchive`) |
| `tools/Invoke-MosaicRotation.ps1` | The same rotation and retention by hand, `-WhatIf` to list what would go |
| `lib/Mosaic.YouTube.ps1` / `Update-YoutubeCache.ps1` | YouTube feeds and their cache; `ConvertTo-VideoExcerpt` keeps the meaningful text of a video description (issue #20: `$VideoPromoPattern` is always promotion, `$VideoLinkPattern` only next to a link) |
| `lib/Mosaic.Config.ps1`, `tools/Update-MosaicConfig.ps1` | Renamed settings (issue #19): tables old → new name (same as `ui/config.py`, a test checks it), old names read in memory (`Rename-SettingKey`, `Rename-ProfileKey`), migration of `.env`, `ui/.env` and the profiles (`Invoke-ConfigMigration`, run by the worker at startup, `-WhatIf`) |
| `i18n/newsletter.<lang>.json` | Newsletter texts |
| `prompts/<lang>/scoring.txt` | Scoring prompt |
| `prompts/<lang>/summaries.txt` | Summaries prompt (NEVER put selection back in it) |
| `prompts/<lang>/highlights.txt` | Highlights prompt |
| `prompts/<lang>/digest.txt` | Sunday editorial prompt (plain text answer; titles of the week only) |
| `ui/main.py` | Web interface: the application, its guards (`one_write_at_a_time`, `same_origin_writes`, damaged files) and the routers it includes |
| `ui/routers/` | Pages, one module per area: `dashboard` (`/`, language, feedback, update banner, `/api/status`), `feeds`, `users`, `settings`, `setup` (`/welcome`, wizard), `logs` (logs, tracking), `stats` (statistics, CSV). A new page goes in the module of its area, as a `@router.get/post` |
| `ui/web.py` | Templates and sign-in (`verify`, wizard redirect), used by every router |
| `ui/core.py` | Data shared by the pages: `feeds.json`, subscriber folders and profiles (`_resolve_user_dir`, invariant 8), `.env` values, archives, delivery status |
| `ui/llm_admin.py`, `ui/settings_forms.py` | AI engine helpers (models of `.env`, servers, connection tests, model installs) / values shared by the Settings tabs and the wizard |
| `ui/settings_store.py`, `ui/config.py` | `.env` access, constants (`APP_VERSION`) |
| `ui/i18n.py`, `ui/locales/fr.json` | Interface translation |
| `ui/update_check.py` | New release check (GitHub API, daily cache in `cache/update-check.json`, `UPDATE_CHECK`; `UPDATE_CHECK_URL` for the tests): dashboard banner, footer badge |
| `ui/feed_moves.py` | Feeds moved between categories and categories merged, in `feeds.json` and in the profiles. A reader keeps the feeds they received; an empty `feed_overrides` list means the whole category, so a choice that becomes empty removes the category from the profile |
| `ui/feed_catalog.py`, `feeds.catalog.json` | Feed catalogue (issue #8): the Mosaic selection (one source per line, name and language required, holds every source of `feeds.example.json`) and the Kagi News list (untrusted: public web addresses only, cached a day in `cache/feed-catalog.json`; `FEED_CATALOG_URL` for the tests). The page only reads and adds addresses of these lists. `origin` (`mosaic` / `kagi`) of a feed in `feeds.json` is for display only |
| `ui/net.py` | Requests to other servers made for a page (issue #61): `within` / `together` (longest wait, DNS included), `CLICK_TIMEOUT`, `error_text` |
| `ui/open_tracking.py` | Opens read from Cloudflare KV (`all_opens`, `user_opens`; `None` = Cloudflare cannot be read, `{}` = nothing or not set up) |
| `ui/static/bootstrap-5.3.3/` | Bootstrap as published, with its license. To update: put the `dist/` files of the new version and its `LICENSE` in a folder named after the version, change the two paths of `base.html` and the hashes of `tests/unit/LocalResources.Tests.ps1` (published by jsDelivr or npm), remove the old folder |
| `ui/feedback.py` | *Give feedback*: details added to the pre-filled GitHub issue (Ollama `/api/ps` for CPU or GPU), issue address, dashboard invitation (delivery statuses) |
| `ui/manage.py` | Password commands (`set-password`, `hash-password`) |
| `ui/storage.py` | Atomic writes and damaged JSON files of the interface (invariant 9) |
| `ui/config_check.py` | Configuration check (issue #21): `check_all()` (feeds.json, every profile; ERROR = the subscriber receives nothing, WARN = a value ignored), run at startup (`log_startup`, `[CHECK]` lines) and at each display of the dashboard and the subscriber page. A new profile field with a rule in the forms or the generator gets its rule here too |
| `ui/git_utils.py` | `GIT_AUTOCOMMIT`: commits only the files git versions (`git check-ignore`), logs a failure and keeps it for the banner of `base.html` until the next commit that works (issue #17) |
| `docker-compose.yml`, `ui/Dockerfile`, `docker/worker.Dockerfile` | Docker install (interface, worker, optional Ollama; `worker-test`: worker image + Pester, profile `test`) |
| `tools/Start-MosaicWorker.ps1` | Worker loop (scheduler every minute, YouTube cache, log rotation and archive retention) |
| `tools/Invoke-MosaicScheduler.ps1` | Scheduler |
| `tools/Invoke-Demo.ps1` | Demo newsletter without LLM or e-mail |
| `tools/Test-PowerShellSyntax.ps1` | PowerShell syntax check |
| `tests/Invoke-Tests.ps1` | Runs the Pester tests: JUnit report, GitHub summary |
| `tests/unit/`, `tests/integration/` | Pester tests (`*.Tests.ps1`): script functions / the real interface |
| `tests/helpers/` | Test helpers (`TestHelpers.ps1`, `MockLlmServer.ps1`, `ReferenceNewsletter.ps1`) |
| `tests/fixtures/reference/` | Data and expected output of the reference newsletter |
| `tests/fixtures/run-report/` | Expected administrator report, English and French |
| `feeds.example.json`, `.env.example` | Templates of `feeds.json` and `.env` (those two are not versioned) |
| `users/<n>/profile.json`, `reports/`, `digest_archives/` | Per-user data (not versioned, except `users/example/`) |
| `state/mosaic.db` | State database (not versioned) |
| `CHANGELOG.md`, `ROADMAP.md` | Version history, planned work |
