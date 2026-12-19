# AGENTS.md — Mosaic (daily AI newsletter)

> Entry point for any AI agent (Claude Code, Codex, Gemini, Cursor…). Project language: **English** (code, comments, logs, docs, commits). Reader-facing text is translated through `i18n/` (newsletter) and `ui/locales/` (interface).

## Read in this order

1. [`CLAUDE.md`](CLAUDE.md) — architecture, invariants not to break, conventions and pitfalls (valid for **every** agent, not only Claude).
2. [`README.md`](README.md) — what it does, installation and configuration.
3. [`CONTRIBUTING.md`](CONTRIBUTING.md) — how to contribute, pull request checklist and the release process.
4. [`CHANGELOG.md`](CHANGELOG.md) then [`ROADMAP.md`](ROADMAP.md) — history and what comes next.

## Minimal rules (details in CLAUDE.md)

- Generator and scripts in **PowerShell 7** (`pwsh`, portable on Linux); the scheduler too; the web interface is Python (FastAPI): do not add another language.
- **One branch per change**; each change bumps the version (`$ScriptVersion`, `APP_VERSION`), adds a `CHANGELOG.md` entry and updates the docs, in the same commit.
- **PowerShell AST check** before any commit (`pwsh tools/ast_check.ps1 -FilePath <file>`) and tests `pwsh tests/Test-*.ps1` (no network, no LLM).
- **Every visible text is translatable**: newsletter strings through `Tr` and `i18n/newsletter.<lang>.json`; interface strings through `_()` / `t(request, …)` with their French entry in `ui/locales/fr.json`.
- **No secret and no personal data** in the repository: `.env`, `ui/.env`, `feeds.json`, `tides-local-ports.json` and `users/*` (except `users/example/`) are never versioned.
- Every optional external dependency (OpenRouter, Cloudflare, tides) must degrade gracefully when it is not configured.
- Docker Compose is the only supported install: after a change under `ui/` or `docker/`, `docker compose up -d --build`.
