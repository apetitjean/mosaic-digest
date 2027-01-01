# Mosaic — your daily AI newsletter, run locally

Mosaic builds a personal newsletter for each reader, every day. It collects the RSS and YouTube feeds you choose, has an LLM score each article against the reader's profile, summarises the best ones and sends the result by e-mail. Everything runs on your own machine with [Ollama](https://ollama.com) or any OpenAI-compatible server (LM Studio, llama.cpp, vLLM, LocalAI…); cloud models are an option, through [OpenRouter](https://openrouter.ai) or any OpenAI-compatible API.

- **Any language**: each reader gets the newsletter in their own language. English and French have their own texts and prompts; other languages (German, Spanish, Italian, Russian…) use the English ones and ask the LLM to write in that language.
- **Bilingual admin interface** (English / French), with a switch in the menu bar.

| | Admin interface | Reader profile | Newsletter |
|---|---|---|---|
| **English** | [![Dashboard](docs/screenshots/en/dashboard.png)](docs/screenshots/en/dashboard.png) | [![Reader profile](docs/screenshots/en/reader.png)](docs/screenshots/en/reader.png) | [![A newsletter in English](docs/screenshots/en/newsletter-preview.webp)](docs/screenshots/en/newsletter.webp) |
| **Français** | [![Tableau de bord](docs/screenshots/fr/dashboard.png)](docs/screenshots/fr/dashboard.png) | [![Profil de lecteur](docs/screenshots/fr/reader.png)](docs/screenshots/fr/reader.png) | [![Une newsletter en français](docs/screenshots/fr/newsletter-preview.webp)](docs/screenshots/fr/newsletter.webp) |

<sub>Demo data: fictitious readers; newsletters generated with gemma4 (e4b for scoring, e2b for summaries) on a small home server, CPU only. Click a newsletter to see it whole.</sub>

---

## What it does

- **Collects** the configured RSS feeds and YouTube channels (last 48 hours, 7-day de-duplication)
- **Scores** each article from 1 to 10 with an LLM, against the reader's profile
- **Filters**: articles above a threshold, a cap per category
- **Summarises** the selected articles with a second LLM call, plus a "Highlights" block
- **Sends** an HTML e-mail (direct SMTP or msmtp)
- **Weekly digest** on Sundays for daily readers: the whole week in one e-mail (an editorial of the week, the top stories with their summary, the videos of the week, then every other article as a title)
- Optional **daily info block**: weather, sunrise/sunset, moon phase, tides (French coast)
- Optional **open tracking** with a Cloudflare Worker pixel
- **Admin web interface** (FastAPI) for feeds, profiles, prompts, models, logs

---

## Architecture

```
┌──────────────────────────────────────────────────────┐
│  Mosaic server (Linux + Docker + PowerShell 7)       │
│                                                      │
│  ┌───────────────┐    ┌──────────────────────────┐   │
│  │ Scheduler     │───▶│ Invoke-Newsletter        │   │
│  │ (PowerShell,  │    │ Generation.ps1           │   │
│  │ every minute) │    │                          │   │
│  └───────────────┘    │  1. Collect RSS/YouTube  │   │
│                       │  2. LLM scoring (pass 1) │   │
│  ┌───────────────┐    │  3. Filter + cap         │   │
│  │ FastAPI UI    │    │  4. LLM summaries (2)    │   │
│  │ Docker :8080  │    │  5. Build HTML           │   │
│  │ feeds, users, │    │  6. Archive + send       │   │
│  │ prompts,      │    └──────────┬───────────────┘   │
│  │ models, logs  │               │                   │
│  └───────────────┘    ┌──────────▼───────────────┐   │
│                       │  LLM provider            │   │
│  /opt/mosaic/         │  • Ollama (local/LAN)    │   │
│  ├── feeds.json       │  • OpenAI-compatible API │   │
│  │                    │  • OpenRouter (optional) │   │
│  ├── .env             └──────────────────────────┘   │
│  ├── prompts/<lang>/   (prompt templates)            │
│  ├── i18n/             (newsletter texts)            │
│  ├── users/<name>/     (profiles, seen articles)     │
│  └── ui/               (FastAPI code + templates)    │
└──────────────────────────────────────────────────────┘
         │                          │
         ▼                          ▼
  SMTP / msmtp               Cloudflare Worker
  (e-mail)                   (open tracking pixel)
```

### Two LLM passes

| Pass | Role | Default model | Prompt |
|------|------|---------------|--------|
| 1 — Scoring | Scores each article 1-10 | `gemma4:e4b` (Ollama) | `prompts/<lang>/scoring.txt` |
| 2 — Summaries | Summarises the selected articles | `gemma4:e2b` (Ollama) | `prompts/<lang>/summaries.txt` + profile |
| Highlights | One-line takeaways of the top articles | same as pass 2 | `prompts/<lang>/highlights.txt` |
| Sunday editorial | 3 to 5 sentences on the themes of the week, from the titles of the week (no scoring: the digest reuses the week's scores and summaries) | same as pass 2 | `prompts/<lang>/digest.txt` |

Models are set globally (`.env`, or the Settings page) and can be overridden per reader (see [Connecting an LLM](#connecting-an-llm)). The defaults are public Ollama models (`ollama pull gemma4:e4b && ollama pull gemma4:e2b`); Mosaic sends the context size with each call (`OLLAMA_NUM_CTX_SCORING`, `OLLAMA_NUM_CTX_SUMMARIES`), so no custom model is needed. `modelfiles/Modelfile.example` shows how to build one anyway (e.g. to pin `num_thread`).

---

## Requirements

- A server with Docker and Docker Compose (Linux, or Docker Desktop on macOS / Windows), x64 or arm64: PowerShell 7, Python and the libraries come in the images
- An LLM: Ollama (on the same machine, another one, or the optional container of `docker-compose.yml`), any OpenAI-compatible server, or a cloud API (OpenRouter, OpenAI…)
- Optional: an SMTP server to send the e-mails (your mail provider, a transactional relay…); without one, newsletters are archived and read in the interface
- Optional: an OpenRouter account, or the key of an OpenAI-compatible API, for cloud models
- Optional: a Cloudflare account for open tracking
- Optional: a free [api-maree.fr](https://api-maree.fr) key for tides (French coast)

---

## Try it in a minute (no LLM, no e-mail)

```bash
git clone https://github.com/apetitjean/mosaic-digest.git mosaic && cd mosaic
docker compose run --rm worker pwsh tools/Invoke-Demo.ps1            # or -Language fr -City Lyon
```

The demo collects the real feeds of `feeds.example.json`, simulates the scores and the summaries, sends nothing, and writes the newsletter to `demo/newsletter-test-demo-<lang>-….html`. Open it in a browser.

---

## Quick start (Docker)

```bash
git clone https://github.com/apetitjean/mosaic-digest.git /opt/mosaic && cd /opt/mosaic
docker compose up -d              # web interface on http://<server>:8080
```

Open `http://<server>:8080`: the first page creates the **administrator account** (user name and password, stored hashed; the EN/FR switch of the menu bar already works there, and the page follows the language of the browser). For safety it stays open only 30 minutes after the start (`FIRST_RUN_WINDOW_MINUTES`; after that, `docker compose restart ui`). You are then signed in, and a **setup wizard** asks, in order:

1. the interface language, the default newsletter language and the time zone (a list by continent);
2. the AI engine: first where it runs (local Ollama, an OpenAI-compatible server or OpenRouter), then the address or key with a connection test that lists the models of the server, one box per pass to pick its model (recommended ones marked), the install of a missing model on Ollama (`gemma4:e4b` and `gemma4:e2b` suggested) with a progress bar, after a confirmation giving its size (and a note when it, or a variant of it, is already installed), and for Ollama the CPU threads and a fast mode per pass (off by default: faster, quality depends on the model); the context sizes keep their defaults (Settings > AI settings > Advanced settings);
3. the SMTP server used to send the e-mails (with a test e-mail), or skip it: without e-mail settings, newsletters are only archived and read in the interface (📖 button);
4. the feeds: the categories of the example list to keep, or an empty list;
5. the first subscriber (name, e-mail, language, delivery time, description), and optionally a first newsletter right away;
6. a summary, with the administrator account (change it later in Settings > Security).

Each step has a Previous and a Next button; Next saves the step. Every test button uses the values typed in the form, saved or not. Every answer is written to `.env` (created from `.env.example`) and can be changed later in **Settings** (General, AI settings, E-mails, Security tabs; the wizard can be run again from there) or by editing `.env` by hand: both the generator and the interface re-read it, no restart is needed.

Two containers: `ui` (web interface) and `worker` (PowerShell: runs the scheduler every minute and refreshes the YouTube cache at `YT_CACHE_REFRESH_UTC`; it replaces cron). The repository folder holds both the code and the data (`feeds.json`, `users/`, `archives/`, `state/`) and is mounted in both; the log is in the `logs` volume and shown on the Logs page.

Ollama:
- already running on the Docker host: `http://host.docker.internal:11434` (the default; on Linux, Ollama must also listen beyond `localhost`: see [Connecting an LLM](#connecting-an-llm));
- on another machine: its address (that Ollama must listen beyond `localhost` too);
- none yet: `docker compose --profile ollama up -d`, then `docker compose exec ollama ollama pull gemma4:e4b` and `… pull gemma4:e2b`, and `http://ollama:11434` as the Ollama address (CPU only as written).

More readers are added on the web interface; **Generate now** on their page starts a newsletter at once, or right after the one being generated. Update: `git pull && docker compose up -d --build`.

Settings renamed by an update are migrated by the worker when it starts: it rewrites `.env` and each `profile.json` that still use an old name, after copying the file as `<file>.pre-migration-<date>`, and writes one `[MIGRATION]` line per change in the log. Until then the old names keep working, and the configuration check lists them. To see what would change first: `docker compose run --rm worker pwsh tools/Update-MosaicConfig.ps1 -WhatIf`. Renamed in 1.5.0 (old names read until 2.0): `OLLAMA_MODEL_RESUMES`, `OLLAMA_NUM_CTX_RESUMES`, `OLLAMA_THINK_RESUMES`, `DEFAULT_RESUMES_PROVIDER`, `RESUME_BATCH_SIZE` (now `…_SUMMARIES`, `SUMMARY_BATCH_SIZE`); in `profile.json`, `a_retenir_max` (now `highlights_max`), `think_resumes`, `or_resumes_model`, and `resumes_provider` / `resumes_model` in `compare_variants` (now `…summaries…`).

### Unattended install

To deploy without any click, give the account and the settings in advance; the account page and the wizard are then skipped:

```bash
cp .env.example .env
docker compose run --rm -T ui python manage.py hash-password --stdin < admin-password.txt   # prints the hash
# in .env: UI_USERNAME=admin, UI_PASSWORD_HASH=<the hash>, SETUP_COMPLETED=true, OLLAMA_URL=..., SMTP_HOST=...
docker compose up -d
```

The password can also come from a Docker secret (no hash in `.env`), in a `docker-compose.override.yml`:

```yaml
services:
  ui:
    environment:
      UI_USERNAME: admin
      UI_PASSWORD_FILE: /run/secrets/mosaic_admin   # the password, or the hash printed by manage.py
    secrets: [mosaic_admin]
secrets:
  mosaic_admin:
    file: ./secrets/mosaic_admin.txt
```

A value left empty in `.env` falls back to the container environment. Forgotten password: `docker compose exec ui python manage.py set-password` (asks it twice; `--user NAME` to rename, `--stdin` for scripts).

---

## Connecting an LLM

Each pass (scoring, summaries) uses one of three providers, chosen in **Settings → AI settings** (or `DEFAULT_SCORING_PROVIDER` / `DEFAULT_SUMMARIES_PROVIDER` in `.env`). The **Test the connection** button checks the provider and the model before you save.

| Provider | For | Configuration (`.env`) |
|----------|-----|------------------------|
| `ollama` (default) | Ollama on this machine, the LAN, or the optional container | `OLLAMA_URL`; models pulled with `ollama pull` |
| `openai` | Any OpenAI-compatible server: LM Studio, llama.cpp `llama-server`, vLLM, LocalAI, Jan, Ollama's `/v1`… or a cloud API: OpenAI, Mistral, Groq… | `OPENAI_BASE_URL` (e.g. `http://192.168.1.20:1234/v1`), `OPENAI_API_KEY` (empty for local servers) |
| `openrouter` | Hundreds of cloud models with one key | `OPENROUTER_API_KEY` |

- **Ollama on the same machine**: from the containers it is `http://host.docker.internal:11434`.
  - *Docker Desktop (macOS, Windows)*: nothing to change, this reaches an Ollama listening on `localhost`.
  - *Linux*: Ollama listens on `127.0.0.1` only by default, which the containers cannot reach ("Test the connection" fails). Make it listen on all interfaces with `sudo systemctl edit ollama`, add the two lines `[Service]` and `Environment="OLLAMA_HOST=0.0.0.0"`, then `sudo systemctl restart ollama` (and read **Security of Ollama** below).
- **No Ollama yet**: `docker compose --profile ollama up -d`, then `docker compose exec ollama ollama pull gemma4:e4b` (and `gemma4:e2b`), and `OLLAMA_URL=http://ollama:11434`. Mosaic sends the context size with each call (`OLLAMA_NUM_CTX_*`).
- **Installing a model from the interface** (Ollama only; OpenAI-compatible servers and OpenRouter have no such API): the 📥 Install button asks the Ollama server to download the model itself (`/api/pull`). The Ollama server therefore needs Internet access and the free disk space announced before the download; Mosaic cannot see that disk (Ollama has no API for it), it lists the models already there with their size and says it plainly when Ollama reports a full disk. Mosaic never deletes a model: use `ollama rm <model>` on the Ollama server.
- **Security of Ollama**: Ollama has no authentication. Anything that reaches its port (11434) can use it, download models to it or delete them. Keep it on your local network or on the Docker network (`docker compose --profile ollama`), never exposed to the Internet; with `OLLAMA_HOST=0.0.0.0`, block port 11434 from outside on your router or firewall.
- **OpenAI-compatible**: the context size is set on the server (e.g. `llama-server -c 32768`, the model settings of LM Studio); give it at least 16k tokens. The model list of the Settings page comes from the server's `/models`.
- **Scoring needs reliable JSON**: small models sometimes fail it (Mosaic asks again, `SCORING_RETRIES`, then falls back). Summaries favour writing quality.
- **Per reader**: the reader's page can use other models (OpenRouter or the OpenAI-compatible server) **instead of** the global ones, or **in addition**, to compare (the reader then gets two newsletters).
- Cloud models receive the article titles and excerpts and the reader's profile description.

---

## Security

- **Keep the web interface on your local network**, or behind a reverse proxy with HTTPS (Caddy, nginx, Traefik…). Over plain HTTP the password crosses the network in clear when you sign in, and so does the session cookie at each page. Never expose port 8080 directly to the Internet.
- **Sign-in**: the page `/login` opens a session. With *Stay signed in*, the browser stays signed in until 30 days without a visit, even after a restart; without it, until it closes (24 hours without a visit at most). *Sign out* ends the session on the server, and a new user name or password ends those of the other browsers. Scripts can still send HTTP Basic credentials (`curl -u`).
- Forms posted from another site are refused. Behind a reverse proxy, pass the original `Host` header (or `X-Forwarded-Host`).
- Subscriber names taken from URLs and forms are checked: a request can only reach the folder of an existing subscriber, never a path outside `users/<subscriber>`.
- **Ollama has no authentication**: keep it off the Internet (see [Connecting an LLM](#connecting-an-llm)).
- `.env` holds the secrets (SMTP password, API keys): each time the interface writes it, the file becomes readable by its owner only (`0600`), even if it was readable by others before, and `.gitignore` keeps it out of git.
- The only request the interface makes by itself is the daily new release check (GitHub API, nothing sent about the install); `UPDATE_CHECK=false` turns it off. The feed catalogue is downloaded from GitHub only when you open its page, and the sites of a topic are contacted when you open that topic. Its pages load nothing from another server: the style sheet and the script ([Bootstrap](https://getbootstrap.com), MIT license) ship with Mosaic.
- **Without Internet access the interface stays usable.** What needs another server (feed detection, cloud models, opens read from Cloudflare) gives up after a few seconds and says so.
- The newsletters load no image from another server. Two exceptions: the tracking pixel, if you turn it on (`TRACKING_URL`), and the video thumbnails of the Sunday digest, served by YouTube.

---

## Languages

| What | Where | How |
|------|-------|-----|
| Newsletter language | `language` field of each profile (Profile page) | `DEFAULT_LANGUAGE` in `.env` for profiles without one |
| Newsletter texts (titles, dates, weather…) | `i18n/newsletter.<lang>.json`: `en`, `fr`, `de`, `es`, `it`, `pt`, `ru`, `zh` (simplified Chinese) | `en` is the base; another file only needs the keys it translates. Another language gets the English texts, with the summaries in its language |
| Prompts | `prompts/<lang>/scoring.txt`, `summaries.txt`, `highlights.txt` | editable per language on the Settings page (AI settings > Advanced settings); no set for a language → English prompts + "write in <language>" |
| Interface | `ui/locales/fr.json` (English text → French) | `UI_LANGUAGE` in `.env` (Settings > General), EN/FR switch in the menu bar (cookie) |
| Category names | `labels` of each category in `feeds.json` (`"labels": {"fr": "Sciences"}`) | Feeds page > Rename: one field per language; no translation → the name itself |

To add a newsletter language, copy `i18n/newsletter.en.json` to the new language code and translate every key but the `llm.*` ones (the instructions inserted into the English prompts); set `culture`, `html_lang` and `llm.language_name` (the English name of the language, used in "write in <language>"). For prompts in that language too, copy `prompts/en/` as well and translate the `llm.*` keys, as `fr` does. `tests/unit/NewsletterLanguages.Tests.ps1` checks a new file once its code is added to the test. To add an interface language, add a `ui/locales/<code>.json` file and its code to `SUPPORTED` in `ui/i18n.py`.

The French name-day line is shown to French readers only. Tides use api-maree.fr, which covers the French coast.

---

## Global configuration (`.env`)

One file for the generator and the web interface, written by the setup wizard and the Settings page (comments and order kept), and re-read at each use. A value can also be set in the environment of the containers (or in an optional `ui/.env`): it is used when `.env` leaves the key empty.

| Variable | Role | Default |
|----------|------|---------|
| `UI_LANGUAGE` | Default interface language (`en` or `fr`) | empty: the browser language until the wizard saves one, English otherwise |
| `UI_USERNAME` / `UI_PASSWORD_HASH` | Administrator of the web interface; the hash is written by the first page, Settings > Security or `python manage.py set-password`. Also read: `UI_PASSWORD_FILE` (a file holding the password or its hash, e.g. a Docker secret) and a plain `UI_PASSWORD` (not recommended). Without any, the first visitor creates the account in the browser | `admin` / — |
| `FIRST_RUN_WINDOW_MINUTES` | Minutes after the start during which the account can be created in the browser (`0` = no limit) | `30` |
| `SETUP_COMPLETED` | `true` once the setup wizard is finished. The wizard opens while it is not `true` and no subscriber exists (an instance set up by hand, with subscribers, is not interrupted) | `false` |
| `CONFIG_SCHEMA` | Version of the setting names, written by the worker after it migrates old names (see *Quick start*); leave it as it is | set by Mosaic |
| `UPDATE_CHECK` | Daily check of the latest Mosaic release on GitHub (Settings > General): a banner on the dashboard and a badge in the footer when a newer version exists, with its release notes and the update command. Only downloads public information: nothing about the install is sent, GitHub sees the IP address of the server as for any download. `false` = no outgoing request | `true` |
| `FEEDBACK_INVITE` | `done` once the dashboard invitation to give feedback (three weeks after the first newsletter sent) was dismissed or feedback was given | empty |
| `GIT_AUTOCOMMIT` | Commit the files changed from the interface in the git repository of the Mosaic folder. Only files that git versions are committed: the prompts by default. `feeds.json` and `users/` hold personal data and are ignored by the default `.gitignore`, so they stay local (remove them from `.gitignore` only in a private repository). A git failure never blocks the change: it is written to the log (`[GIT]`) and shown at the top of the interface until a commit works again | `false` |
| `DEFAULT_LANGUAGE` | Newsletter language of the profiles without one | `en` |
| `OLLAMA_URL` | Ollama API URL | `http://host.docker.internal:11434` |
| `OLLAMA_NUM_THREAD` | CPU threads per Ollama call (`num_thread`); `0` lets Ollama choose (about the number of physical cores), right in most cases. If you set a number, keep it below the logical cores (vCPUs) Ollama may use: taking them all can make it much slower | `0` |
| `OLLAMA_DRAFT` | Some models (`gemma4:e4b`, `gemma4:e2b`) contain a small draft model meant to write faster (speculative decoding). It helps a graphics card but can slow a processor down a lot. Unset: turned off when Ollama runs the model without a graphics card. `true`: always left to the model; `false`: always off. Not related to the fast mode | — |
| `OLLAMA_MODEL_SCORING` | Scoring model (of the chosen provider, despite the name) | `gemma4:e4b` |
| `OLLAMA_MODEL_SUMMARIES` | Summaries model (same) | `gemma4:e2b` |
| `OLLAMA_NUM_CTX_SCORING` / `OLLAMA_NUM_CTX_SUMMARIES` | Context window sent with each call (tokens; Settings > AI settings > Advanced settings); `0` keeps the model's own setting, only for a model whose Modelfile sets `num_ctx` (otherwise Ollama's small default cuts the text: the page warns) | `48000` / `20480` |
| `MOSAIC_TIMEZONE` | Time zone of the delivery times | `Europe/Paris` |
| `OLLAMA_THINK_SCORING` / `OLLAMA_THINK_SUMMARIES` | Fast mode of each pass (one switch per pass in the wizard and Settings): `false` turns off the model's reasoning (scoring about 2.5× faster, summaries about 40 %; quality depends on the model); unset: reasoning on (default). The newsletter footer names the setting used by each pass (fast mode, reasoning on, or model default) | — |
| `SCORE_OFFSET` | Integer added to the scores (kept within 1-10), -5 to 5 in Settings › AI settings › Advanced settings: makes up for a strict model. Turning on the fast mode of the scoring sets `2` when no offset is set | `0` |
| `SCORING_STRUCTURED_OUTPUT` | The scoring answer must follow a JSON schema listing every article key, each an integer from 1 to 10 (Ollama `format`; `response_format` on an OpenAI-compatible server, left out for the run when the server refuses it). `false`: the prompt alone | `true` |
| `SCORING_BATCH_SIZE` | Articles and videos per scoring call (Settings › AI settings › Advanced settings): 10 to 200, or `0` for the whole list in one call. A small model (about 3 B or less: Gemma 4 E2B, Nemotron 3.5 E2B) needs 20 to 40, as it gives nearly the same low score to everything in a long list; a medium one (Gemma 4 E4B) works with `40` or `0`; larger and cloud models: not measured, 40 to 200 or `0` | `40` |
| `SCORING_RETRIES` / `SUMMARY_RETRIES` / `HIGHLIGHTS_RETRIES` | Most new attempts after a failed or incomplete answer (same place), 0 to 3: per batch for the scoring and the summaries, per newsletter for the highlights. Only what is missing is asked again, or everything when the answer is unusable | `1` / `2` / `1` |
| `DEFAULT_SCORING_PROVIDER` / `DEFAULT_SUMMARIES_PROVIDER` | `ollama`, `openai` or `openrouter` | `ollama` |
| `OPENROUTER_API_KEY` | OpenRouter API key (optional) | — |
| `OPENAI_BASE_URL` / `OPENAI_API_KEY` | OpenAI-compatible server (provider `openai`); key optional | — |
| `OPENAI_TIMEOUT_SEC` | Timeout of one OpenAI-compatible call | `1800` |
| `MAIL_FROM` / `MAIL_FROM_NAME` | Sender of the e-mails | — |
| `ADMIN_EMAIL` | Administrator address (Settings › E-mails): one e-mail when a newsletter was sent without scores or with partial scores, with the error and what was done; subscribers are never told. The setup wizard fills in the address of the first subscriber | empty (no e-mail) |
| `RUN_REPORT` | Report of the newsletters to `ADMIN_EMAIL` (Settings › E-mails), see *Statistics and administrator report* | `false` |
| `RUN_REPORT_DAYS` | Days of the report, `mon,tue,…`; it covers the time since the previous report day (Monday to Friday: Monday's covers the weekend) | empty (every day) |
| `RUN_REPORT_TIME` | Time of the report, `HH:MM`, in `MOSAIC_TIMEZONE` | `07:30` |
| `RUN_REPORT_DELAY_MINUTES` | A newsletter sent later than this after its delivery time is listed among the problems of the report | `30` |
| `UI_URL` | Address of the interface (`http://mosaic.local:8080`), for the link of the report to the Statistics page | empty (no link) |
| `RUN_HISTORY_DAYS` | Days of newsletter history kept (Statistics page, report) | `0` (everything) |
| `LOG_MAX_MB` | The worker renames the shared log `newsletter.log.1` once it reaches this size (`0`: never), see *Logs* | `20` |
| `LOG_KEEP` | Old logs kept (`newsletter.log.1` … `.N`, at least 1) | `5` |
| `ARCHIVE_RETENTION_DAYS` | Archives (`archives/<name>/`) and scoring reports (`users/<name>/reports/`) older than this many days are removed once a day (at least 7) | empty (everything kept) |
| `SMTP_HOST` / `SMTP_PORT` / `SMTP_USER` / `SMTP_PASSWORD` / `SMTP_SECURITY` | Direct SMTP (`starttls`, `ssl` or `none`); when `SMTP_HOST` is empty, msmtp is used (`MSMTP_ACCOUNT`, else the default account). With neither, newsletters are only archived (status in `archives/<subscriber>/delivery.json`, 📖 button of the dashboard) | — |
| `LOG_LEVEL` | `DEBUG` adds the raw LLM answers, the scoring details and the subscribers found valid by the configuration check to the log (troubleshooting) | `INFO` |
| `HOURS_BACK` | Collection window, in hours | `48` |
| `MAX_PER_FEED` | Max articles per feed | `3` |
| `SUMMARY_BATCH_SIZE` | Articles per summaries call | `15` |
| `YT_CACHE_PREFER_HOURS` | A YouTube feed cache newer than this is used without a request | `12` |
| `YT_CACHE_MAX_HOURS` | Max age of the fallback cache when YouTube answers with an error | `72` |
| `API_TIDES_KEY` | api-maree.fr key for the tides | — |
| `TRACKING_URL` | Cloudflare Worker URL of the tracking pixel | — |
| `CF_ACCOUNT_ID` / `CF_API_TOKEN` / `CF_KV_NAMESPACE_ID` | Read access to the Worker's KV, for the Delivery tracking page | — |
| `DIGEST_TOP` | Sunday digest: top stories shown with their summary (at most 2 of the same category) | `6` |
| `DIGEST_MAX_VIDEOS` | Sunday digest: videos of the week (at most 2 of the same category); `0` = none | `8` |
| `DIGEST_MAX_ARTICLES` / `DIGEST_MAX_PER_CAT` | Sunday digest: optional caps on the articles of the week, in total and per category (the lowest scores go first); empty or `0` = every article sent during the week at or above the reader's threshold | — |
| `DIGEST_EDITORIAL` | Sunday digest: `false` = no editorial of the week (one call to the summaries model per reader, prompt `prompts/<lang>/digest.txt`); a failed call never stops the digest | `true` |
| `DIGEST_EDITORIAL_TIMEOUT_SEC` | Time limit of the editorial call | `300` |
| `DIGEST_MAX_BYTES` | Sunday digest: above this size, the last titles are counted instead of listed (Gmail cuts messages above about 102 KB) | `95000` |

Scheduler: `MOSAIC_DIR` (default `/opt/mosaic`) and `MOSAIC_TIMEZONE`, read in `.env` at each pass.

Docker only (`.env`): `UI_PORT` (default `8080`), `YT_CACHE_REFRESH_UTC` (default `11:00,20:30`). Every script writes its log to `MOSAIC_LOG_FILE` (default `/var/log/newsletter.log`; `/var/log/mosaic/newsletter.log` in the containers).

---

## Reader profile (`users/<name>/profile.json`)

Each reader has a folder with:
- `profile.json` — settings (below)
- `reports/` — scoring report of each run, including `Complete`, `Partial` or `Missing` scoring status and the sources read, items analysed and items kept (same counts as the newsletter footer)

Fields (only `name` and `email` are required):

| Field | Default | Description |
|-------|---------|-------------|
| `name` | — | First name shown in the newsletter; changed with **Rename** on the subscriber page, which also renames the folders `users/<folder>` and `archives/<folder>` (folder = name in lower case, accents removed) |
| `email` | — | Recipient address |
| `enabled` | `true` | On/off |
| `language` | `DEFAULT_LANGUAGE` | Newsletter language (any culture code: `en`, `fr`, `de`, `es`…; `lang` is accepted too) |
| `categories` | `null` | Active categories (`null` = none, not "all") |
| `category_order` | `null` | Order of the categories in the newsletter and in the Sunday digest, chosen by dragging them on the subscriber page; `null` = the order of `feeds.json` (the best score first in the digest). A category followed but not listed comes after the others |
| `max_per_cat` | `6` | Max articles per category |
| `max_videos_per_cat` | `3` | Max YouTube videos per category (0 = no videos); a video must also reach `score_threshold` |
| `source_languages` | `[]` | Languages of the sources the reader receives (ISO 639-1 codes, e.g. `["fr", "ru"]`); empty = every language. See *Feeds and categories* for how the language of an item is known |
| `include_unknown_language` | `true` | With `source_languages` set: keep the items whose language stays unknown (`false` drops them) |
| `highlights_max` | `3` | Number of highlights (1-5) |
| `delivery_time` | — | Delivery time `"HH:MM"` (local time, `00:00` to `23:59`; empty = no scheduled delivery). The generation starts early enough to be ready about 5 minutes before, from the time the last two took (25 minutes before for a new reader), and the newsletter leaves as soon as it is ready. The interface refuses any other value and saves nothing |
| `frequency` / `weekly_day` | `daily` / `5` | `daily` (Mon-Sat + Sunday digest) or `weekly` (on `weekly_day`, 0 = Monday) |
| `feed_overrides` | `{}` | Per-feed overrides |
| `description` | `""` | Reader profile injected in the scoring prompt and in every summaries batch (a longer text makes every generation longer); max 4000 characters: a longer text is refused, never cut |
| `score_threshold` | `7` | Minimum score to keep an article or a video |
| `min_articles_kept` | `3` | Articles kept even below the threshold |
| `think_scoring` / `think_summaries` | unset | `true`/`false`: the model's reasoning for scoring / for summaries and highlights (fast mode = `false`); wins over `OLLAMA_THINK_*` |
| `score_offset` | unset | Integer added to the scores (kept within 1-10), e.g. `2` for a model without reasoning; wins over `SCORE_OFFSET` |
| `weather_enabled` | `false` | Weather / ephemeris / tides block |
| `weather_city` / `weather_country_code` | `""` / `FR` | Reference town (Open-Meteo geocoding, in the newsletter language) |
| `weather_units` | `auto` | `metric` (°C, km/h, mm), `imperial` (°F, mph, in) or `auto`: imperial for US, LR and MM, metric elsewhere. Alerts keep the same thresholds, shown in these units |
| `weather_ephemeris` | `true` | Sunrise/sunset, moon phase |
| `weather_nameday` | `true` | Name day (French readers only) |
| `weather_tides` / `weather_tides_city` | `false` / `""` | Tide times (French coast); empty city = `weather_city`. Ports missing from the API: `tides-local-ports.json` (reference port + offset) |
| `weather_tides_offset_min` | automatic | Manual tide offset, in minutes |
| `or_provider` | `openrouter` | Provider of the reader's own models: `openrouter` or `openai` |
| `or_scoring_model` / `or_summaries_model` | `""` | The reader's own models (summaries: same as scoring when empty) |
| `or_enabled` | `false` | Use the reader's own models |
| `or_mode` | `replace` | `replace`: instead of the global models; `compare`: in addition (two newsletters) |
| `compare_variants` | — | Advanced, by hand only: `[{name, scoring_provider, scoring_model, summaries_provider, summaries_model}]`, one newsletter per variant |

---

## Testing without sending e-mail

```bash
# Quick test (~30 s): simulated scores, no e-mail, article memory unchanged
pwsh ./Invoke-NewsletterGeneration.ps1 -User alice -MockAI

# Real generation, HTML written to /tmp/ (or MOSAIC_TEST_OUTPUT_DIR), nothing sent
pwsh ./Invoke-NewsletterGeneration.ps1 -User alice -TestMode
```

With Docker, prefix with `docker compose run --rm worker` (e.g. `docker compose run --rm worker pwsh Invoke-NewsletterGeneration.ps1 -User alice -MockAI`). The unit tests and the continuous integration are described in [`AGENTS.md`](AGENTS.md) (*Checks before committing*).

The browser tests start a real local Uvicorn server with temporary data; one of them opens every page in a browser that reaches nothing but Mosaic. They need the UI requirements, Playwright and Chromium, but no account, external service or e-mail:

```bash
python -m pip install -r ui/requirements.txt playwright==1.58.0
python -m playwright install --with-deps chromium
python tests/browser/run_tests.py
```

`MOSAIC_TEST_CHROMIUM` can point to an existing Chrome/Chromium executable.

---

## Feeds and categories (`feeds.json`)

A list of categories, each with a name, an emoji, an optional `color` (hex, used in the e-mail) and a list of feeds. Edited from the interface (`/feeds`). Not versioned: created from `feeds.example.json` (12 categories, about 90 checked feeds: AI, tech, cybersecurity, open source, science, space, robotics, home automation…) on first start. YouTube channels can be added from a channel URL or imported from a Google Takeout export.

A feed may sit in several categories. An item found in more than one of a reader's categories is scored and sent once, in the category the scoring model finds best among them (the first one if it gives no valid answer).

In a feed of releases (`https://github.com/<owner>/<repo>/releases.atom`, GitLab, Gitea…), each version is an item. When a project publishes several of the same branch (7.6.10 and 7.6.11) the same day, only the latest is kept: a stable version rather than a pre-release, then the highest number. Two branches (an LTS 7.6.11 and a current 7.7.1) stay two items.

Each feed can declare its language: `"language": "de"` (an ISO 639-1 code), `"auto"`, or nothing. The Feeds page shows it on the line of the feed and changes it in its details (⋯), and fills it from the RSS `<language>` element when a feed is detected. Readers who choose the languages of their sources (`source_languages`, reader page) only receive items in those languages:

- an item of a feed with a declared language, or whose feed gives one (RSS `<language>`, Atom `xml:lang`), and not in the reader's languages, is dropped **before scoring**, at no cost for the model;
- an item of unknown language (YouTube channels, feeds without `<language>`, feeds set to `"auto"` because they mix languages or declare a wrong one) is marked for the scoring model, which also gives its language; the code then drops it if the reader does not read it;
- an item whose language stays unknown is kept, unless the reader unchecked *Include items whose language is unknown* (`include_unknown_language`).

The scoring report lists the dropped items (language, before or after scoring) and counts the unknown ones kept. Readers who choose no language get every item, as before.

Moving feeds to another category on the Feeds page updates the readers' profiles: everyone keeps the feeds they received (the category is added to a profile that does not have it, with these feeds only). Merging two categories gives the whole merged category to those who followed either of them, except those who chose their feeds one by one: they keep exactly their choice (a summary names everyone before). Renaming a category updates the profiles too; deleting one removes it from them (the confirmation says how many readers use it). A category a profile names but `feeds.json` no longer has (file edited by hand, for example) is ignored: struck through on the dashboard, named on the reader page (saving the profile removes it) and in the log (`Unknown categories ignored: …`). A reader left with no known category gets no newsletter, and the dashboard and the log say so.

---

## Admin interface

| Route | Description |
|-------|-------------|
| `/login` | Sign-in, with *Stay signed in* |
| `/` | Dashboard: readers, generation status |
| `/feeds` | Categories (folded, in alphabetical order) and their feeds: number of readers, feeds that the last newsletter could not read, duplicates, search and filters; ⋯ on a line opens its actions; ticked feeds are moved to another category or deleted together, and two categories can be merged |
| `/feeds/catalog` | Sources to add, by topic: the Mosaic selection (`feeds.catalog.json`) and the public list of [Kagi News](https://github.com/kagisearch/kite-public) (MIT licence, not checked by Mosaic), with the site, origin, latest article and titles of each feed. Nothing is added without a click |
| `/users/<name>` | Reader profile, one form and one Save: description first (tips and examples to start from), delivery, categories and feeds, newsletter content (articles, highlights, videos, weather), folded advanced settings (other models for this reader, article memory), then the follow-up (generation history, opens). **Save and generate now** saves first |
| `/settings` | Tabs General, AI settings (server, model and fast mode of each pass, thresholds; folded advanced settings: context sizes, prompts per language), E-mails, Security |
| `/tracking` | Open heatmap |
| `/stats` | Statistics of the newsletters (see below), CSV export (`/stats.csv`) |
| `/feedback` | *Give feedback* (link in the footer): opens a new GitHub issue filled in with the text typed and, if the box stays checked, the version, AI providers and models and Ollama's CPU or GPU use, all shown before. Mosaic sends nothing itself; readers, addresses and feeds are never added. Three weeks after the first newsletter sent, the dashboard invites once to give feedback (*No thanks* ends it, `FEEDBACK_INVITE=done` in `.env`) |
| `/logs` | Live logs |
| `/api/status` | JSON status of the running generations |

---

### Statistics and administrator report

Each newsletter generated (each variant in compare mode) leaves one record in the state database: start, end, delivery time, sending time and delay, result (sent, archived, failed, dry run, or skipped with nothing to send), sources read and in error, articles and videos analysed and kept, summaries and highlights, scoring status, size, the time of each phase (collection, scoring, summaries, highlights, rendering, sending), and for each LLM pass the provider, server version, model, base model, family, parameter size, quantization, context size, threads, temperature, mode (fast, reasoning or the model's own setting), calls and failed calls, tokens in and out, and tokens per second. **Counts only**: no article, video, feed or channel name, title or address. `-MockAI` runs leave no record.

- **Statistics** (`/stats`, administrator only): period and subscriber filters, totals, averages per model and pass and per version (to see what a model or an update changed), one line per newsletter, and a CSV export with every field.
- **Speed of the models, day by day** (same page): tokens per second, tokens written per call, threads, context, server version, processor temperature and time slowed down by heat (Docker hides this last one from the containers: `—`), to find when and why the models changed speed. The temperature and the machine recorded are those of the worker: they concern the models only when Ollama runs on the same physical machine.
- **Report by e-mail**: in Settings › E-mails, *Send me a report of the newsletters sent* sends one e-mail to `ADMIN_EMAIL` on the chosen days at the chosen time, in the language of the interface. It covers the time since the previous report day, says how many newsletters are still being generated (they go in the next report), and starts with the problems: failed sending, newsletter without scores or with partial scores, feeds in error, late newsletter, and a model at least 25 % slower than over the 7 days before (at least 3 days of measures), with what changed since (version of Ollama or of the model, threads, kernel, restart) and the heat of the processor (time slowed down, or a temperature of 90 °C and more when the system does not give that time). The worker sends it (scheduler), once per report day, even after a restart.

---

## Data, backup and restore

Mosaic keeps two kinds of data in its folder:

- the **configuration**, as files you can edit, version (`GIT_AUTOCOMMIT`) and copy: `.env`, `feeds.json`, `users/<name>/profile.json`, `prompts/`;
- the **state** it changes all the time, in one SQLite database, `state/mosaic.db`: the articles already sent to each reader (7-day de-duplication), the delivery status of each newsletter, the articles of the week for the Sunday digest, the scheduler queue and the latest scoring outcome. The archives (`archives/<name>/*.html`, `*.md`) and the scoring reports (`users/<name>/reports/`) stay files.

Before 1.6 the state was kept in JSON files (`users/<name>/seen_articles.json`, `weekly_digest_cache.json`, `archives/<name>/delivery.json`, `queue.json`). The worker imports them into the database when it starts (the interface does it too, at the first use), and renames each one `<file>.migrated`: you can delete those once the new version works. A damaged file is not imported: it is kept as `<file>.corrupt-<time>`, with an `[ERROR]` line in the log.

**Backup.** Copy the configuration files above, and the database with the SQLite online backup, which gives a consistent copy while Mosaic runs:

```bash
docker compose exec worker python3 /opt/mosaic/ui/state_db.py --root /opt/mosaic backup /opt/mosaic/state/backup.db
```

A plain copy of `state/mosaic.db` is consistent only with the containers stopped (`docker compose stop`, then copy `state/` whole).

**Restore.** `docker compose stop`, put the files back, replace `state/mosaic.db` with the backup (and delete `state/mosaic.db-wal` and `state/mosaic.db-shm` if they are there), then `docker compose up -d`. A database of an older version is brought up to date at the first start; a database written by a newer version of Mosaic is refused, with an `[ERROR]` line: update Mosaic first.

---

## Logs

`docker compose logs -f worker` / `ui`; the generation log is in the `logs` volume (`/var/log/mosaic/newsletter.log`) and on the Logs page. Its **Warnings and errors** button (`/logs?level=problems`) shows only the `[WARN]` and `[ERROR]` lines, with their count.

**Rotation and retention.** The worker renames the log `newsletter.log.1` (then `.2` … up to `LOG_KEEP`, the oldest removed) once it reaches `LOG_MAX_MB`, and a new log starts; the Logs page shows the current one, and the feed health of the Feeds page reads the rotated ones too. With `ARCHIVE_RETENTION_DAYS` set, it also removes once a day the dated archives (`archives/<name>/2026-03-01*.html`, `.md`) and scoring reports (`users/<name>/reports/scoring-*.md`) older than that, never less than 7 days and never another file (delivery statuses and the digest are in the state database). Each operation is a `[ROTATION]` line in the log. To see what would go, without changing anything:

```bash
docker compose exec worker pwsh tools/Invoke-MosaicRotation.ps1 -WhatIf
```

**Configuration check.** Each time the interface starts, it checks `feeds.json` and every `profile.json` and writes the result in the log: `[INFO] [CHECK] Configuration check: N subscriber(s), N problem(s)`, then one `[ERROR]` or `[WARN]` line per problem (with `LOG_LEVEL=DEBUG`, one line per valid subscriber too). An ERROR means the subscriber receives nothing (damaged file, missing or invalid e-mail address, invalid delivery time, no category left in `feeds.json`, OpenRouter models without `OPENROUTER_API_KEY`); a WARN means a value is ignored or replaced by its default. The dashboard lists the same problems with a link to each subscriber, and the subscriber page shows its own. A paused subscriber is not checked.

---

## Contributing

- [`CONTRIBUTING.md`](CONTRIBUTING.md): issues, pull requests, release process.
- [`AGENTS.md`](AGENTS.md): the technical reference for changing the code (rules, implementation, invariants, file map), for humans and AI agents alike. `CLAUDE.md` only imports it for Claude Code.

---

## Licence

[MIT](LICENSE) — © 2026 Arnaud PETITJEAN
