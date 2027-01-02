# Changelog

All notable changes to Mosaic, following [Semantic Versioning](https://semver.org): a new major version for any change that breaks an existing `.env`, `profile.json` or `feeds.json`, always with upgrade notes. One version number for the whole product: generator and digest (`$ScriptVersion`), web interface (`APP_VERSION`). Changes not yet released are listed under *Unreleased*; the version is set when releasing.

## [1.9.4] - 2027-01-02

### Added
- Subscriber page: the total of the feeds and categories selected, and about how long a newsletter takes with them. Both follow the boxes as they are ticked. The time is a range, taken from the last 7 generations made with the same models (those of the other subscribers for a new one): the same feeds publish more on some days. Without enough history, no time is shown.

### Changed
- Subscriber page: before the first newsletter, the note under the delivery time says that 20 minutes are planned, instead of giving them as the time of a generation.

## [1.9.3] - 2027-01-02

### Added
- Sign-in page with *Stay signed in*, instead of the password window of the browser, which asked again each time it was restarted. With the box ticked, the browser stays signed in until 30 days without a visit. A *Sign out* button ends the session, and a new user name or password signs out the other browsers. Scripts that send HTTP Basic credentials work as before. No setting changes.

### Fixed
- Summaries asked again for a whole batch because of one misplaced quote: a small model sometimes writes bare double quotes inside a summary, or forgets the final brace, and the answer is then not valid JSON. Mosaic now recovers the summaries from that answer, without a new call, and asks again only for those it cannot recover. The log shows `Summaries JSON repaired: 15/15 recovered`.
- A web address in a summary or a highlight (`https://…`) made the whole answer unreadable: what follows `//` was removed as a comment.

## [1.9.2] - 2027-01-01

### Changed
- Worker image: PowerShell 7.6.11 (LTS, supported until November 2028) instead of 7.5, which Microsoft no longer supports since 2026-11-10. It is now installed on Ubuntu 24.04 from the PowerShell release on GitHub, at a fixed version checked by SHA-256, because the Microsoft image used until now had stayed at 7.5.0. The image is also built natively for arm64. To update: `docker compose up -d --build`; no setting changes.
- Less memory with Ollama: the scoring model is unloaded before the summaries when they use another model, instead of staying in memory beside it for 5 minutes.

### Fixed
- Recommended models (`gemma4:e4b`, `gemma4:e2b`) much slower than expected without a graphics card: their current files contain a draft model, meant to write faster, which slows a processor down. Mosaic now turns it off when Ollama runs the model without a graphics card; nothing changes with one, or for a model without a draft model. New optional setting `OLLAMA_DRAFT` (`true` or `false`) to decide yourself.
- CPU threads of Ollama (`OLLAMA_NUM_THREAD`): the Settings page, `.env.example`, the README and the example Modelfile advised to use every core given to Ollama, which can make it much slower. They now advise to keep `0` (Ollama's choice) or, if a number is set, to stay below the logical cores Ollama may use. The example Modelfile no longer sets 8 threads. An existing setting is not changed.

## [1.9.1] - 2026-12-30

### Added
- Page of a subscriber: drag the categories to choose their order in the newsletter, with the mouse, a finger or the ↑ and ↓ keys. The Sunday digest follows it too, instead of putting the best score first. Without a chosen order, nothing changes.

## [1.9.0] - 2026-12-30

### Added
- Feeds page › *Browse the catalogue*: find sources by topic and add them to a category (#8). Two separate lists: a selection shipped with Mosaic (132 sources, 40 of them in French), and the public catalogue of [Kagi News](https://github.com/kagisearch/kite-public) (about 225 topics and 11,000 feeds, MIT licence), downloaded when the page is opened, at most once a day; its countries and regions are folded below the topics. Opening a topic shows the name, language, latest article and titles of each feed; one that does not answer cannot be added, nor one already present. A new category is named in the language of the interface, and keeps its names in the other languages for their newsletters. The site and the origin of each feed are always shown, also on the Feeds page after the import. Nothing is added without a click.
- Feeds page: tick feeds (or all those shown in a category) to move them to another category, existing or new, or to delete them together; a single feed can be moved from its details (⋯). Every subscriber keeps the feeds they received: a category they do not follow is added to their profile with these feeds only, and a feed they had left out stays out. A feed that the category already has is not added twice.
- Feeds page: merge two categories (⋯ › *Merge with…*). One is kept, with its name, emoji and translations; the feeds of the other join it without duplicates. Subscribers who followed either of them follow the whole merged category; those who chose their feeds one by one keep exactly their choice. A summary names them before the merge is confirmed.

### Changed
- Newsletter: a feed whose site is slow, overloaded or asked too often (no answer in 20 seconds, 429, 5xx) is asked again once at the end of the collection. It is in error only when both tries fail. A refusal (403) or a missing page (404) is not asked again.
- Feeds page: made readable with hundreds of feeds. The categories are folded and in alphabetical order, one line each with the number of sites, YouTube channels, readers and feeds in error; those left open are remembered. A search finds a feed or a category, and filters show the feeds in error, the categories without a reader and the feeds present more than once. The address, language, test and deletion of a feed are in its details (⋯), and the page comes back to the same place after a change. It now fits a phone.
- Scheduled newsletters start according to the time the last two generations of the subscriber took, instead of always 25 minutes before the delivery time: earlier with a slow model, later with a fast one, and one after the other when several are due at the same time. They still leave as soon as they are ready, about 5 minutes before the delivery time. A subscriber without history keeps the 25 minutes.
- Queue: *Generate now* comes right after the newsletter being generated, before the scheduled ones, and moves a newsletter already waiting to the front. The scheduled ones follow by delivery time.
- One scheduled newsletter a day for each subscriber: changing the delivery time after it has left no longer sends a second one (use *Generate now*).
- The page of a subscriber and *Generate now* announce times worked out from the past generations.

### Fixed
- Feeds page: deleting a feed whose address is twice in the same category deleted both.
- Feeds page: a category with a `/` in its name could not be renamed or deleted, nor its feeds changed.
- Feeds page › *Rename*: the name shown in the English newsletters can be set too, for a category named in another language.
- A feed with blank lines before its XML declaration was refused as invalid by the newsletter.
- Some feeds that work were never read by the newsletter: those of a site that redirects https to http and back, and those of a site that sends a browser a page to solve. Mosaic now introduces itself as `mosaic-digest`, not as a browser, and the *Test* button of the Feeds page asks for a feed in the same way as a newsletter, so both get the same answer. *Test* also gives the error of the site (403, 429…).
- Feeds page: a feed was shown in error for 7 days after a single failure, even when read again since. Only a feed whose last reading failed is now; its details say when and why, and a successful *Test* ends the warning at once.
- Dashboard: *Running* and *Queue #* were never shown.
- A newsletter was lost when the worker was stopped at the exact minute of its start; it is now caught up until its delivery time.
- A disabled subscriber no longer takes a place in the queue.
- A generation for a delivery just after midnight started the day before, and its archive had the wrong date.

## [1.8.4] - 2026-12-27

### Changed
- Newsletters: the YouTube icon of the videos was loaded from Google each time the e-mail was opened. It is now part of the e-mail itself, with nothing to download, and looks the same on a phone and on a computer (#61).
- Web interface: Bootstrap ships with Mosaic instead of being loaded from jsDelivr. The pages load nothing from another server and work without Internet access (#61).
- Feeds of releases (GitHub, GitLab, Gitea…): when a project publishes several versions of the same branch (7.6.10 and 7.6.11) the same day, only the latest is kept, a stable version rather than a pre-release, then the highest number (#10). Two branches, such as an LTS and a current one, stay two items.

### Fixed
- Without Internet access, the settings and the page of a subscriber took up to 20 seconds to display, and testing or detecting a feed stopped the whole interface for the same time. Each page now waits 5 seconds at most for another server, and a failed check names the server that does not answer (#61).
- Delivery tracking: when Cloudflare cannot be read, the page says so instead of showing no open (#61).

## [1.8.3] - 2026-12-24

### Added
- The description of the YouTube videos is given to the model, like the excerpt of an article: until now a video was scored and summarized from its title only (#20). Links, sponsors, calls to subscribe, keywords and time codes are left out, and the first meaningful text is kept, up to `DESC_MAX_LEN` characters.

## [1.8.2] - 2026-12-24

### Fixed
- Administrator report: it was never sent. The scheduler did not pass the sender of the e-mails (`MAIL_FROM`) to the sending code, which stopped with an error visible in the log only. The sender is now always read from the settings.
- An e-mail accepted by the server is no longer reported as failed when the server answers an error at the end of the connection.

### Changed
- An e-mail is tried again when the server does not answer, drops the connection or asks to try later: 3 attempts in all, 30 then 60 seconds apart, for the newsletters, the Sunday digest and the alerts. A refusal (wrong password, unknown address) is still reported at once. The administrator report is tried again 3 and 6 minutes later, without delaying the newsletters.

## [1.8.1] - 2026-12-23

### Added
- Settings › AI settings › Advanced settings: points added to every score, for every subscriber, from -5 to 5 (`SCORE_OFFSET`, until now in `.env` only). They make up for a strict model when the newsletters come out too thin. The page names the subscribers whose profile has its own value.

### Changed
- Saving the models no longer resets the points added to the scores: turning on the fast mode of the scoring suggests 2 points when none are set, turning it off removes only those 2 points, and any other value stays.

## [1.8.0] - 2026-12-23

### Added
- Settings › AI settings › Advanced settings: number of articles and videos per scoring call, with its limits and a recommendation for the scoring models in use, and number of new attempts of each pass (failed scoring, missing summaries, missing highlights), 0 to 3 (#50). In `.env`: `SCORING_BATCH_SIZE`, `SCORING_RETRIES`, `SUMMARY_RETRIES`, `HIGHLIGHTS_RETRIES`.

### Changed
- The articles and videos are scored in batches of 40 instead of one call (#50): with a long list, a small model (Gemma 4 E2B, Nemotron 3.5 E2B) gave nearly the same low score to everything and the newsletter came out nearly empty. A batch that fails no longer loses the scores of the others.
- New attempts are counted in one total per batch (#50): after an unusable scoring answer asked again in full, the scores still missing are asked again only if an attempt is left. An empty summary now counts as a missing one, and the missing summaries can be asked again twice.
- Readable model names on the Statistics page and in the administrator report, for example "Gemma 4 E4B · 9.6 GB · without reasoning": name, size on disk, and the reasoning setting really sent (with, without, or not specified: the model decides). The exact name of the model stays in the tooltip of the page and in the CSV export.

### Fixed
- Generation report of a subscriber: the scoring model shown was always the one of `.env`, even when the subscriber (or a variant) used another one. It now names the model that really scored, with its reasoning setting.
- Slowdown of a model in the administrator report: the heat of the processor was never mentioned in a Docker install, as Docker hides the time slowed down by heat from the containers. The report now goes by the temperature (90 °C and more) when that time is unknown.
- The same line no longer names a change of the cores allowed: those recorded are the cores of the worker, not those of Ollama.

## [1.7.1] - 2026-12-23

### Changed
- The run history holds what is needed to explain a change of speed. For each LLM pass: size of the model on disk, fingerprint and date, threads in force and where they come from (setting or model), context and memory really loaded, share on the graphics card, reasoning seen or not, tokens written per call, times of loading, prompt reading and writing, both speeds, hottest processor temperature and time slowed down by heat, and the same figures call by call. For each newsletter: processor, cores allowed, memory, load, kernel, last boot and PowerShell version of the machine of the worker (never its name nor address). The Statistics page shows the speed of the models day by day, and the CSV export has every new field.
- The administrator report says when a model is at least 25 % slower than over the 7 days before, what changed since (version of Ollama or of the model, threads, kernel, restart of the machine), and whether the processor was slowed down by heat.

### Fixed
- The history gave `0` threads when they are set in the model (`num_thread` of the Modelfile) rather than by `OLLAMA_NUM_THREAD`.

## [1.7.0] - 2026-12-22

### Added
- The shared log is rotated and old archives can be removed (#25). The worker renames `newsletter.log` as `newsletter.log.1` (older ones shifted, `LOG_KEEP` kept, default 5) once it reaches `LOG_MAX_MB` (default 20; `0` turns it off), so it no longer grows forever; the Feeds page still finds the feeds in error in the rotated logs. With `ARCHIVE_RETENTION_DAYS` (empty by default: nothing is removed), it also removes once a day the dated archives and scoring reports older than that, never less than 7 days and never another file. Each operation is logged (`[ROTATION]`); `tools/Invoke-MosaicRotation.ps1 -WhatIf` shows what would go.

## [1.6.0] - 2026-12-22

### Added
- Statistics of the newsletters and a report for the administrator (#29). Each newsletter leaves one record in the state database (counts only, no article or feed name): the time of each phase, sources, articles and videos analysed and kept, size, delay against the delivery time, result, and for each LLM pass the model and its details (base model, size, quantization, context, threads, temperature, mode), calls, failures, tokens and tokens per second. A new *Statistics* page (`/stats`) filters them by period and subscriber, averages them per model and per version, and exports them as CSV. In Settings › E-mails, an opt-in report sends them to `ADMIN_EMAIL` on the chosen days at the chosen time, with the problems first. New settings `RUN_REPORT`, `RUN_REPORT_DAYS`, `RUN_REPORT_TIME`, `RUN_REPORT_DELAY_MINUTES`, `UI_URL`, `RUN_HISTORY_DAYS`.
- Scoring problems are told to the administrator, and only to them (#28): a new setting `ADMIN_EMAIL` (Settings › E-mails, filled in with the address of the first subscriber by the setup wizard, empty on existing installs) gets one e-mail per newsletter sent without scores or with partial scores, with the error and what was done; the dashboard shows the same problems for today and yesterday, and the scoring report says it at the top. Subscribers are never told.
- The newsletter footer and generation report show what was read (#27): enabled RSS feeds and YouTube channels attempted during collection, articles and videos analysed after de-duplication and the already-seen filter, and items actually kept in each variant. The labels say *new* articles and videos (those not sent before, analysed by the scoring), and the timing line now holds the durations only: the counts it used to repeat (`44/96 articles kept · 20 video(s)`) are in the source lines. Source failures appear only when non-zero, the YouTube chip is omitted when the subscriber has no YouTube source, and labels are localized in every shipped language. The same `SourceStat` object feeds the HTML, Markdown archive and administrator report.

### Changed
- State data move to one SQLite database, `state/mosaic.db` (#22): the articles already sent, the delivery statuses, the digest cache of the week, the scheduler queue and the latest scoring outcome. Each change is one transaction, so a write of the interface and one of the worker can no longer erase each other, and a stop during a write leaves nothing half-written. The configuration stays in files (`.env`, `feeds.json`, `profile.json`, `prompts/`). The old JSON state files are imported once (worker start, or first use) and kept as `*.json.migrated`; a damaged one is set aside and logged. Both sides go through one data layer, `ui/state_db.py` (Python standard library, already in both images). Backup and restore: README, *Data, backup and restore*.
- The scoring answer follows a JSON schema listing every article key (#28): Ollama's `format` (structured outputs), `response_format` on OpenAI-compatible servers (left out for the run when a server refuses it). A small model can no longer break the JSON or forget a key. `SCORING_STRUCTURED_OUTPUT=false` goes back to the prompt alone.

### Fixed
- An answer with no usable score at all (empty, not JSON) no longer sends the newsletter without scores at once: the whole scoring is asked again once, at temperature 0.1 (#28).

## [1.5.2] - 2026-12-22

### Fixed
- A malformed or incomplete scoring answer no longer discards every usable score (#28). Unambiguous entries in the `scores` object are recovered, missing items get one targeted retry at temperature 0.1, and recovered scores are never overwritten. A failed retry keeps the recovered scores. The scoring report shows the scoring status (see #32 below), and warnings explain partial or total scoring failure. Items still without a score keep the existing selection behavior.
- Highlights: when the model writes fewer sentences than top articles (2 for 3), the articles left without a sentence are asked again **once**, on their own, and the sentences received are kept in the articles' order (#30). The existing new call after an empty or unreadable answer stays and counts as the only retry: one new attempt at most per newsletter for the highlights. Extra sentences beyond the number of articles are dropped. Log: `Highlights missing: 1/3 — targeted retry`, then `Highlights generated: 3/3` or `Highlights still missing after the retry: 1`.
- Scoring follow-up of #31 (#32): the status says `Complete after retry` when the retry or the recovery ends with every item scored (it said `Partial`), and `Partial (157/160)` with the counts otherwise. The category and the language that the retry answer gives for a retried item are used, never over the first answer. A score outside 1–10 or not an integer (`0`, `12`, `7.5`, `"high"`) in a valid answer is left out for that item only and asked again by the targeted retry, with a log line; an integer written as text or as `9.0` is accepted. Before, the out-of-range value was kept, and a single non-integer value made the whole answer go through the recovery.

### Contributing
- The reference newsletter normalizes numeric source dates in prompts, which are generated relative to the current day. This keeps its comparison reproducible after the fixture date; article content and generated newsletters are unchanged.

## [1.5.1] - 2026-12-20

### Security
- Dynamic feed and tracking results and health details are rendered as text rather than HTML. Feed selection and test buttons use event listeners and data attributes, preserving names and URLs containing quotes. Browser regression tests cover RSS, YouTube, errors, tooltips, tracking details and ordinary controls.
- Archived newsletters are served with a sandboxed Content Security Policy, `nosniff` and `no-referrer`: their text, inline styles, images and links remain readable, while scripts and forms are blocked and the document receives an opaque origin.

### Fixed
- A feed with a bare `&` (`<category>FM&M</category>`), which is not valid XML, is read again instead of being lost at every run: the bare `&` are escaped and the feed is read a second time. A feed that still cannot be read gives one short log line (`Fetch error [RSS] <feed>: not a valid RSS/Atom feed: <reason, line and position>`): the whole content of the feed used to be written to the log at each failure, which made the log grow by megabytes a day.

## [1.5.0] - 2026-12-20

### Changed
- English names for the settings that were in French (#19): in `.env`, `OLLAMA_MODEL_SUMMARIES`, `OLLAMA_NUM_CTX_SUMMARIES`, `OLLAMA_THINK_SUMMARIES`, `DEFAULT_SUMMARIES_PROVIDER`, `SUMMARY_BATCH_SIZE` (were `…RESUMES…`, `RESUME_BATCH_SIZE`); in `profile.json`, `highlights_max` (was `a_retenir_max`), `think_summaries`, `or_summaries_model`, and `summaries_provider` / `summaries_model` in `compare_variants`; in the prompts, the JSON keys `summaries` and `highlights` (were `resumes` and `faits`). **Nothing to do when updating**: the worker migrates `.env`, `ui/.env` and every profile when it starts, with a copy of each file changed (`<file>.pre-migration-<date>`) and a `[MIGRATION]` line per change in the log (`tools/Update-MosaicConfig.ps1`, `-WhatIf` to preview). Until then, and until 2.0, the old names are still read and the configuration check lists them; the old JSON keys stay accepted for customised prompts.

### Fixed
- The Markdown archive (`archives/<subscriber>/<date>.md`) keeps the summary and the link of each article again (#24). Every paragraph was dropped (the replacement `"$1`n"` let PowerShell expand `$1` itself), links were lost when `href` was not the first attribute of the tag, and the indentation of the HTML made headings and lists show as code blocks. The archives written before keep their gaps; the `.html` copy next to each one is complete.
- A message of `GIT_AUTOCOMMIT` (other models of a subscriber switched on or off) was partly in French.

### Contributing
- The newsletter script is split into files under `lib/`, one area at a time, each step checked by the reference newsletter (#19): `lib/Mosaic.Feeds.ps1` (collection, languages, duplicates, memory of the articles sent), `lib/Mosaic.Selection.ps1` (threshold, caps, videos, top stories, categories and languages chosen at scoring), `lib/Mosaic.Scoring.ps1` (LLM passes: scoring, summaries, highlights, report), `lib/Mosaic.Render.ps1` (HTML, Markdown archive, tracking pixel), `lib/Mosaic.DailyInfo.ps1` (weather, moon, name day, tides), `lib/Mosaic.Delivery.ps1` (sending, delivery status, digest cache). The libraries already apart move there too, with dotted names: `lib/Mosaic.Llm.ps1`, `lib/Mosaic.I18n.ps1`, `lib/Mosaic.Mail.ps1` (was `Mail-Transport.ps1`), `lib/Mosaic.Storage.ps1`, `lib/Mosaic.YouTube.ps1` (was `Youtube-Feeds.ps1`); `tools/ast_check.ps1` becomes `tools/Test-PowerShellSyntax.ps1`. The script itself keeps its settings, the log, the profile and the pipeline (2,653 → 590 lines). Functions moved there are renamed to the naming rule (`Get-FeedItem`, `Merge-DuplicateItem`, `Get-UserSeenUrl`, `Select-ArticleByScore`, `Select-TopVideo`, `Select-TopStory`, `Invoke-LlmScoring`, `Invoke-LlmSummary`, `Invoke-LlmHighlight`, `ConvertTo-HtmlEncoded`, `Get-NameDay`, `Get-TideData`: no provider name in functions that work with every provider…), and the tests load the files themselves.
- The web interface is split the same way (#19): `ui/main.py` (2,805 lines) keeps the application and its guards; the pages are FastAPI routers in `ui/routers/` (`dashboard`, `feeds`, `users`, `settings`, `setup`, `logs`), the shared helpers in `ui/web.py` (templates, sign-in), `ui/core.py` (feeds, subscribers, archives) and `ui/llm_admin.py` (AI engine). Code moved as it was: same 62 routes, same names, same behaviour.
- One place resolves the model of each pass (#19): `Resolve-PassModel` gives provider, model, reasoning and context window to scoring, summaries, highlights and the Sunday editorial. Two calls without an explicit model were wrong (not reached by the newsletter, which always names the model): the highlights used an empty model, and scoring ignored `DEFAULT_SCORING_PROVIDER`.
- Internal names in English too (#19): `SummaryMap` (was `ResumesMap`), `$script:OllamaModelSummary`, `SummaryBatchSize`… in the scripts, the `Highlights` list (was `ARetenir`), `HIGHLIGHTS_DEFAULT/MIN/MAX` in `ui/config.py`, the `nl-highlights` classes of the newsletter HTML (were `nl-retenir`). The entries of `weekly_digest_cache.json` keep their summary under `summary` (was `resume`); the digest still reads `resume` in a cache written before.
- PowerShell naming rule (#19): every function is `Verb-Noun` with an approved verb, a singular noun and English words. `tests/unit/Naming.Tests.ps1` refuses a name that breaks it. All 34 old names are renamed, the helper functions of the tests included; `Tr` stays as the short alias of `Get-LocalizedString`, and `Archive-DigestCache` becomes `Backup-DigestCache`.
- Reference newsletter (#19): `tests/integration/ReferenceNewsletter.Tests.ps1` runs the whole generation on frozen data (local RSS feeds, a cached YouTube channel, a fake LLM that always gives the same answers), without network, and compares the newsletter, its Markdown archive and the prompts sent to the LLM with `tests/fixtures/reference/expected.*`. Moving or renaming code must leave them unchanged; a change meant to alter them rewrites the reference with `MOSAIC_UPDATE_REFERENCE=1`, and the diff is reviewed in the pull request. A route of the fake LLM server set by a test now replaces a built-in answer.

## [1.4.0] - 2026-12-20

### Added
- Configuration check (#21). When the interface starts, it checks `feeds.json` and every subscriber's `profile.json` and writes a summary and one line per problem in the log (`[CHECK]`, ERROR when the subscriber would receive nothing: damaged file, missing or invalid e-mail address, invalid delivery time, no category or none left in `feeds.json`, OpenRouter models without a key; WARN when a value is ignored). The dashboard lists the problems with a link to each subscriber, and the subscriber page shows its own; both are checked again at each display, so a fixed profile leaves the list at once. With `LOG_LEVEL=DEBUG`, the log also names each subscriber found valid. The Logs page can show only the warnings and errors, with their count (`/logs?level=problems`).

### Security
- Toast notifications are built with DOM nodes and their message is assigned with `textContent`, so text containing HTML metacharacters is displayed literally instead of being parsed as markup. The URL parameter reader also avoids decoding the value a second time. A Playwright browser regression test covers literal markup, normal notifications, accessibility attributes and percent signs (#23).
- `.env` (SMTP password, API keys) is made readable by its owner only (`0600`) each time the interface writes it, also when an existing file was readable by others; it was only enforced on creation. The new file is written to a private temporary file, then swapped in (#17).

### Fixed
- JSON files are no longer rewritten in place (#15). The interface and the worker write each file to a temporary file, then swap it in: a stop of the container during a write leaves the old file whole, and the other process never reads half a file. A damaged file is no longer read as empty and silently overwritten: `feeds.json` or a `profile.json` is reported on its page (and in the log) and left as it is until it is fixed or restored, the other subscribers keep working; a damaged article memory, delivery status or digest cache is kept aside as `<name>.corrupt-<time>`, logged as an ERROR, and a new one is started. Saves of the interface are made one at a time (two tabs saving at once erased each other's changes), and "clear today's memory" waits until the subscriber's generation is over.
- A newsletter that fails to send no longer loses its articles (#16). They are remembered (`seen_articles.json`, 7 days) only once the newsletter is delivered — sent, or archived when no e-mail is configured — so "Generate now" or the next run sends them. In compare mode they are remembered once, by the first variant delivered. A server that accepts an e-mail but reports a failure, or a crash right after sending, can now send the same articles twice: a duplicate rather than a silent loss.
- A subscriber's delivery time and description follow one rule on creation (also in the setup wizard) and on update (#14). Only real times from `00:00` to `23:59` are accepted (`7:05` is stored as `07:05`, empty = no scheduled delivery); `99:99` used to be saved and then broke the subscriber page with an error 500, and a value like `7h` silently turned the deliveries off. A description over 4,000 characters is refused on creation too, instead of being cut. Every value is checked before anything is written: a refused creation leaves no folder behind. A `profile.json` with an invalid time, written by hand or by an older version, no longer breaks any page.
- `GIT_AUTOCOMMIT` no longer fails silently (#17). It commits only the files git versions (the prompts by default) and never forces in `feeds.json` or `users/`, ignored as personal data; an unchanged file is not an error. A real git failure is written to the log (`[WARN] [GIT]`, git's own error line) and shown at the top of every page of the interface until a commit works again.

### Contributing
- Interface tests: `Send-RawHttp` sends the head and the body of a request in one write; a server that answered before reading the body could reset the connection and fail a `PathSafety` test at random in CI.

## [1.3.0] - 2026-12-20

### Changed
- The Sunday digest is now the whole week, not a best of 15 articles (#7). It makes no scoring call: it reuses the scores and summaries of the week.
  - **Editorial of the week** (new): 3 to 5 sentences on the themes of the week, written from the week's titles by the summaries model (its fast mode included). New prompt `prompts/<lang>/digest.txt` (English and French), editable in Settings > AI settings > Advanced settings > *Sunday digest*. `DIGEST_EDITORIAL=false` turns it off; a failed or late call (`DIGEST_EDITORIAL_TIMEOUT_SEC`, 300 s) never stops the digest.
  - **Top stories**: the 6 best articles of the week (`DIGEST_TOP`), at most 2 of the same category, with their summary.
  - **Videos of the week** (new): the 8 best videos sent during the week (`DIGEST_MAX_VIDEOS`), at most 2 of the same category, with their thumbnail. Daily runs now keep the videos they send in the weekly cache, so they appear from the first full week after the upgrade.
  - **Everything else**: every other article sent during the week, by category, one line each (title, source, date).
  - The digest follows each reader's `score_threshold` instead of a fixed 7, and leaves out the articles added on a quiet day only to reach `min_articles_kept`.
  - No cap by default: `DIGEST_MAX_ARTICLES` and `DIGEST_MAX_PER_CAT` (formerly 15 and 5 by default) are now optional caps. Remove them from `.env` to get the whole week.
  - Size guard: above `DIGEST_MAX_BYTES` (95,000), the last titles are counted instead of listed, so that Gmail (about 102 KB) never cuts the message.
- The LLM access (model settings, `Invoke-LLMCall`, model variants) moves to `Mosaic-Llm.ps1`, shared by the newsletter and the digest; `Invoke-LLMCall` gains an optional time limit.

### Contributing
- Changes now pile up under *Unreleased* in this file, and the version is bumped only when releasing (`AGENTS.md` › *Versioning*, `CONTRIBUTING.md` › *Releasing*): one release with several features is one minor version, not one version per feature.

## [1.2.0] - 2026-12-19

### Added
- The newsletter footer says, for each pass run on Ollama, whether reasoning was off (fast mode), on, or left to the model default, next to its model: two newsletters, or the two of a reader in "compare" mode, can now be told apart (#3). Nothing is shown for OpenRouter and OpenAI-compatible servers, which do not receive this setting.
- Imperial units in the weather block (#4): a per-reader `weather_units` setting (Units, next to the weather town on the reader page): `metric` (°C, km/h, mm), `imperial` (°F, mph, in) or `auto`, the default: imperial for the United States, Liberia and Myanmar, metric elsewhere. The weather alerts follow the same units with unchanged thresholds; only the display is converted. The interface and newsletter languages stay independent of the units.
- Newsletters in German, Spanish, Italian, Portuguese, Russian and simplified Chinese now have their headings, weather, dates, footer and Sunday digest in the reader's language, not in English (#2): new `i18n/newsletter.<code>.json` files for `de`, `es`, `it`, `pt`, `ru` and `zh`, each with its date culture. They use the English prompts, which ask for the summaries in the reader's language. Chinese (`zh`) is added to the languages of the reader page and of the setup wizard.
- The interface tells the administrator when a new version of Mosaic is published (#9): a banner on the dashboard, with the release notes link and the update command, and a badge next to the version in the footer. The banner can be dismissed until the next version. The latest release is read from the GitHub API once a day in the background (pages never wait for it); drafts and pre-releases are ignored, errors are only logged. Nothing about the install is sent. On by default; *Tell me when a new version of Mosaic is available* in Settings > General (`UPDATE_CHECK=false`) turns it off.
- Each reader can choose the languages of their sources, so a reader who does not read English, or a feed in an unexpected language, no longer fills the newsletter with items they cannot read (#11). *Source languages* on the reader page (`source_languages`; none checked = every language, as before).
  - Each feed has a language (Feeds page, `"language"` in `feeds.json`), filled from the RSS `<language>` element when a feed is detected; without one, the feed's own `<language>` (or Atom `xml:lang`) is used. Items of another language are dropped before scoring, at no cost for the model.
  - Items of unknown language (YouTube channels, feeds without a language, feeds set to *Detect per item (AI)*) get their language from the scoring pass; the code then drops those the reader does not read. A new `{{LANGUAGE_RULE}}` placeholder in the scoring prompts (a prompt edited before this version gets the rule at its end).
  - *Include items whose language is unknown* (`include_unknown_language`, on by default) decides for the items whose language stays unknown.
  - The scoring report lists the items dropped by language and counts the unknown ones kept.
- *Give feedback* at the bottom of every page (#13): a short form (what works, what does not, an idea, or a bug report) that opens a new GitHub issue filled in with the text and, if the box stays checked, the Mosaic version, the AI providers and models and whether Ollama runs the model on CPU or GPU, all shown on the form first. Mosaic sends nothing itself: the administrator reads and edits the issue on GitHub before submitting it. Readers, addresses, feeds and descriptions are never added.
- Three weeks after the first newsletter sent, the dashboard invites once to give feedback; *No thanks* ends it.
- *Feedback* and *Bug report* issue templates in the repository.

### Fixed
- The interface tests no longer contact GitHub: the new release check (#9) is off in `Start-MosaicUi` unless a test turns it on. Its late answer could make a path-safety test fail at random, and tests must not use the network.

## [1.1.8] - 2026-12-19

### Fixed
- A reader whose categories are not in `feeds.json` no longer gets nothing in silence (#1):
  - deleting a category on the Feeds page removes it from the readers' profiles (categories, order, feed choices), as renaming already updated them; the confirmation says how many readers use it;
  - the dashboard strikes through an unknown category, with a "No known category: nothing to send" badge when none is left;
  - the reader page names the categories that no longer exist (saving the profile removes them);
  - the log says `Unknown categories ignored: …`, and explains a skipped newsletter (no category, or none known) instead of `No content`.

## [1.1.7] - 2026-12-19

### Docker
- The production worker image no longer contains Pester. The tests use a separate image, the `test` stage of `docker/worker.Dockerfile`, through the new `worker-test` service of the `test` profile, never started by `docker compose up`: `docker compose run --rm worker-test pwsh tests/Invoke-Tests.ps1 -Suite Unit`. CI checks that the production image has no Pester. To get the lighter image on an existing install: `docker compose up -d --build`.

## [1.1.6] - 2026-12-19

### Tests
- End of the move to Pester: the former `tests/Test-*.ps1` files are removed, and CI runs and reports the Pester tests only (`tests/Invoke-Tests.ps1`). Every former check has its Pester test. To run them: `AGENTS.md` › *Checks before committing*.

## [1.1.5] - 2026-12-19

### Contributing
- New rule *Tests first* (`AGENTS.md` › *Rules*, step 4 of the *Workflow*): PowerShell code and the server side of the interface are written test first, and a bug fix starts with a test that reproduces it; browser-only behaviour is checked by hand and described in the pull request. The pull request checklist of `CONTRIBUTING.md` asks for it.

## [1.1.4] - 2026-12-19

### Tests
- The interface tests are now Pester tests in `tests/integration/` (`PathSafety`, `UiSmoke`, `Setup`): 469 tests. Each subscriber name that tries to leave `users/` is now checked on each route as a test of its own (276 cases instead of one global check), so a failure names the route and the name. The category label and delivery status checks, which need no interface, moved to `tests/unit/LabelsAndDelivery.Tests.ps1`. The former `tests/Test-*.ps1` interface files still run until the CI reports only on Pester.
- `Start-MosaicUi` gives its variables to the server process only (`-Environment`, an empty `-Username` for a first run without account), so no test file changes the environment of the next one; new `Invoke-MosaicUi`, an HTTP request that never follows redirects.

## [1.1.3] - 2026-12-19

### Tests
- The unit tests are now Pester tests in `tests/unit/` (`ARetenir`, `LlmProviders`, `Resumes`, `Scheduler`, `Selection`, `Tides`, `Youtube`): 231 tests, one per former check, with table-driven cases where a check was repeated over values. The checks that a script parses and defines a function are gone: loading the functions already fails otherwise. The scheduler tests that need `/proc` are reported as skipped, with the reason, instead of silently left out. The former `tests/Test-*.ps1` unit files still run until the move is complete.

## [1.1.2] - 2026-12-19

### Tests
- Start of the move of the tests to [Pester](https://pester.dev) 6.3.0, exactly that version, with the `Should-*` assertions only (the old `Should -Be` syntax is disabled). This first step brings the tools; the existing `tests/Test-*.ps1` files keep running and move one by one:
  - `tests/Invoke-Tests.ps1` runs `tests/unit/` and `tests/integration/`, writes a JUnit report and, in GitHub Actions, a summary table on the page of the run; without the interface requirements the integration tests are skipped with the reason, `-RequireUi` makes them run (CI).
  - Shared helpers in `tests/helpers/TestHelpers.ps1` (functions of a script loaded from its syntax tree, the real interface started and stopped, raw HTTP requests); `MockLlmServer.ps1` moved there.
  - The worker image includes Pester; CI runs the Pester tests, keeps the JUnit reports as artifacts and runs the unit tests inside the worker image.

## [1.1.1] - 2026-12-19

### Security
- Stricter validation of subscriber names in the web interface, the scheduler and the generators. Upgrade recommended.

### Tests
- New `tests/Test-PathSafety.ps1`, run by CI.

### Upgrading
- `git pull`, then `docker compose up -d --build`. Subscriber folders must be named with letters, digits, `_` or `-`, as the interface creates them; a folder created by hand with another name is no longer shown: rename it.

## [1.1.0] - 2026-12-19

### Fixed
- An item reached through several of the reader's categories (a feed listed in two categories, or two feeds publishing the same link) is now scored once and sent once (#6, part 1). Items are matched by URL, ignoring the scheme, `www.`, a trailing slash, the fragment and tracking parameters (`utm_*`, `fbclid`…); YouTube videos by their id.

### Added
- For such an item, the scoring pass picks the best-fitting category among those it was found in (#6, part 2): the candidates are listed next to the item and the model answers in a `categories` object of the same JSON, with no extra LLM call. A missing or invalid answer keeps the item in its first category. The scoring report shows `found in A, B → B`.
- Scoring prompts: new `{{CATEGORY_RULE}}` placeholder, filled only when some item has several categories. A customised `prompts/<lang>/scoring.txt` without it still works; the category is then the first one.

### Documentation
- Newsletter screenshots: the README shows the top of each newsletter and links to the whole one (`docs/screenshots/<lang>/newsletter-preview.webp` and `newsletter.webp`, WebP instead of PNG). Both are captured at the same zoom and carry the same date. The French one is made with this version: no release notes, a video that passed the score threshold.

## [1.0.2] - 2026-12-19

### Fixed
- YouTube videos now follow the reader's score threshold (`score_threshold`), like articles (#5). A low-scored video, or one the model did not score, is no longer sent; only when scoring fails entirely are the most recent videos kept. New tests: `tests/Test-Selection.ps1`.

## [1.0.1] - 2026-12-19

### Fixed
- The example feed list (`feeds.example.json`) no longer contains GitHub release feeds (Zigbee2MQTT, ESPHome, PowerShell, DSC v3): every release, betas included, became an "article" of its own and filled whole sections with version numbers. 92 checked feeds remain. Existing `feeds.json` files are not changed: remove such feeds on the Feeds page if needed.

### Documentation
- Documentation reorganised so that each fact is written in one file only:
  - `AGENTS.md` is now the single technical reference for humans and every AI agent (rules, workflow, versioning, checks, implementation, critical invariants, pitfalls, file map); `CLAUDE.md` only imports it for Claude Code.
  - `README.md` keeps the user documentation and the configuration reference; its `profile.json` table gains the fields that were only listed for agents (`feed_overrides`, `think_*`, `score_offset`, `weather_ephemeris`, `weather_nameday`, `weather_tides_offset_min`, `compare_variants`); the developer sections (checks, CI, key files) moved to `AGENTS.md`.
  - New `CONTRIBUTING.md`: issues, pull requests and the release process (the Git tag `vX.Y.Z` must match the version in every place listed in `AGENTS.md` › *Versioning*).

## [1.0.0] - 2026-12-17 — first public release

Mosaic ran privately every day from April 2026 before this release.

### Newsletter
- Personal daily newsletter per reader: RSS and YouTube feeds of the last 48 hours, scored by an LLM against the reader's profile, filtered and capped by category **by the code** (not the LLM), then summarised.
- "Highlights" block: one-line takeaways of the best articles.
- Daily info block: weather, sunrise/sunset, moon, name day, tides with official coefficients (French coast, api-maree.fr).
- Weekly digest on Sunday for daily readers, or a weekly newsletter on a chosen day.
- **Any language**: texts in `i18n/newsletter.<lang>.json` (English and French included); other languages use the English texts and ask the LLM to write in theirs. Prompts per language in `prompts/<lang>/`.
- Category names translated per newsletter language (`labels` in `feeds.json`, editable on the Feeds page; French names included in the example list).
- E-mail through direct SMTP or msmtp; optional open tracking with a Cloudflare Worker.

### LLM providers
- **Ollama** (default, public models `gemma4:e4b` / `gemma4:e2b`, context size sent with each call), **any OpenAI-compatible server** (LM Studio, llama.cpp, vLLM, LocalAI, OpenAI, Mistral, Groq…) and **OpenRouter**, chosen per pass (scoring, summaries).
- Per-reader models, instead of the global ones or in addition to compare them.
- Unattended install: account from `UI_USERNAME` + `UI_PASSWORD_HASH` or `UI_PASSWORD_FILE` (Docker secret), wizard skipped with `SETUP_COMPLETED=true`; `ui/manage.py set-password` (forgotten password) and `hash-password`.
- Subscriber page simplified: one form and one Save (the description was a second form), description first with writing tips and three examples to start from (also on the new-subscriber page, which now asks for it, and in the wizard); delivery, categories, content, then folded **Advanced settings** (other models for this reader, explained, with an "active" badge; article memory) and the follow-up. "Save and generate now" no longer loses unsaved changes.
- Settings page with classic tabs (General, AI settings, E-mails, Security). **AI settings** gathers the server, the model and fast mode of each pass and the thresholds; the prompts (per language) and the context sizes sit in a folded **Advanced settings** block with a warning (setting `0` on a model whose Modelfile has no `num_ctx` is flagged). The wizard no longer asks for the context sizes.
- "Test the connection" button on the Settings page; a fast mode per pass (no reasoning, `OLLAMA_THINK_*`; off by default) with `SCORE_OFFSET` for scoring; CPU threads of Ollama (`OLLAMA_NUM_THREAD`).
- Robust JSON handling: three attempts, then a title-only fallback.

### Web interface
- **Setup wizard on the first run**, after the administrator account (created on the first page, without a password printed in the log; it stays open 30 minutes after the start, `FIRST_RUN_WINDOW_MINUTES`), in 6 steps: languages and time zone (list by continent), AI engine (where it runs first, then a connection test that lists the models of the server, one box per pass, recommended models marked, install of a missing Ollama model with a progress bar, after a confirmation that gives the download size and a warning when the model or a variant of it is already there, the models already on the server with their size, and a plain message when the disk of the Ollama server is full; a warning when a QAT variant is chosen with the fast mode), SMTP with test e-mail or skip, feeds, first subscriber, summary (with the account). Each step has Previous and Next buttons (Next saves). Every test uses the values typed in the form, saved or not. Every answer is written to `.env` and stays editable in Settings (General, AI settings, E-mails, Security) or by hand, without a restart.
- Interface language: the EN/FR switch works on every page, the first-run page included (no sign-in needed); while `UI_LANGUAGE` is not set, the interface follows the language of the browser. Two leftover English labels translated (back to the dashboard, provider).
- Run history of a subscriber: scoring report and logs of that run (from its start to its end) to download, next to 📖 Read (the separate HTML download is gone: Read shows the same file).
- Protection against cross-site forms: a write request coming from another site is refused (the browser would re-send the HTTP Basic credentials by itself); works behind a reverse proxy (`X-Forwarded-Host`).
- Works without e-mail settings: newsletters (and digests) are then only archived; the dashboard and the subscriber page show the latest newsletter (📖) with a "not sent" badge.
- A single `.env` for the generator and the interface (`ui/.env` is no longer needed; still read when present).
- Subscribers can be renamed (their folders and archives follow).
- The categories of a subscriber are always stored as an explicit list, even when all are ticked: a category added later stays off until it is ticked (an empty list sends nothing, and the dashboard says so).
- Bilingual (English / French) admin interface: readers, feeds and categories, YouTube channel import, prompts per language, models, filtering thresholds, logs, scoring reports, open statistics.
- Scheduler in PowerShell (`tools/Invoke-MosaicScheduler.ps1`, every minute) with a global queue (one generation at a time) and a "Generate now" button.

### Install and quality
- README: installing a model from the interface (Ollama only; the Ollama server downloads it, Mosaic never deletes one) and why Ollama must stay off the Internet (no authentication).
- README: screenshots in English and French (demo data, newsletters with the weather header) and the clone address of the public repository.
- README: Ollama on the same machine, Docker Desktop versus Linux (`OLLAMA_HOST=0.0.0.0` through `systemctl edit ollama`).
- README Security section: keep the interface on the local network or behind HTTPS, Ollama off the Internet, `.env` readable by its owner only.
- `LOG_LEVEL`: `INFO` by default; `DEBUG` adds the raw LLM answers and the scoring details.
- Current dependencies: FastAPI 0.168, Starlette 1.10, Uvicorn 0.58, Jinja2 3.1.6, HTTPX 0.29, python-multipart 0.0.36, feedparser 6.0.14.
- `docker compose up -d`: interface + worker (scheduler and YouTube cache, no cron), optional Ollama container (`--profile ollama`). Docker Compose is the only supported install.
- Example feed list to start from (`feeds.example.json`): 12 categories and about 100 international feeds, YouTube channels included, all checked as live.
- Demo in a minute, without LLM or e-mail: `tools/Invoke-Demo.ps1` shows the real layout with the real feeds and weather; scores and summaries are placeholders. Its temporary reader and archive folder are removed afterwards.
- YouTube feed cache against the night-time 404s of YouTube.
- Tests without network or LLM (`tests/`), interface smoke test, CI (PowerShell AST, tests, Docker builds, secret scan).
