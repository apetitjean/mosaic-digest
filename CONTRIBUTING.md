# Contributing to Mosaic

Thank you for your interest in Mosaic. Code contributions are the most useful: pick an item from the [roadmap](ROADMAP.md) or an [open issue](https://github.com/apetitjean/mosaic-digest/issues), discuss it in an issue first, then send a pull request.

This file covers issues, pull requests and releases. Each rule of the project is written in one file only: the map is in [`AGENTS.md`](AGENTS.md) › *Where things are documented*.

## Ways to contribute

- **Give feedback**: *Give feedback* at the bottom of every page of the interface opens a new issue filled in with your text and, if you leave the box checked, your version, AI providers and models, and whether Ollama runs on CPU or GPU. You read and edit it on GitHub before submitting. The *Feedback* and *Bug report* templates (`.github/ISSUE_TEMPLATE/`) ask for the same details.
- **Report a bug**: open an issue with what happened, what you expected, the steps to reproduce, your Mosaic version (shown in the interface footer) and the relevant lines of the log (Logs page). Remove any personal data: e-mail addresses, reader descriptions, server addresses.
- **Suggest an improvement**: open an issue describing the need before writing code, so we can agree on the approach.
- **Suggest a source** (RSS feed or YouTube channel) for the Mosaic selection of the catalogue: open an issue with its name, address, language and topic, or send a pull request that adds one line to `feeds.catalog.json` (the feed must answer, be public and have recent articles). Sources of the other list of the catalogue are proposed to [Kagi News](https://github.com/kagisearch/kite-public), which maintains it.
- **Send a pull request**: see below.

## Pull requests

1. Install Mosaic for development as described in the [README](README.md) (Docker Compose, *Testing without sending e-mail*).
2. Read [`AGENTS.md`](AGENTS.md) before changing the code: its *Rules* and *Critical invariants* apply to every contribution.
3. One topic per pull request.
4. Before opening the pull request, check that:
   - [ ] each change of PowerShell code or of the interface's server side comes with the Pester test written first (`AGENTS.md` › *Rules*, *Tests first*), and a browser-only change says in the pull request how it was checked by hand;
   - [ ] the *Checks before committing* of `AGENTS.md` pass;
   - [ ] the change is listed under `## [Unreleased]` in `CHANGELOG.md` and the docs are updated, as `AGENTS.md` › *Versioning* requires (the version stays as it is);
   - [ ] the change was tried without sending e-mail, and the log checked.

## Releasing (maintainers)

1. On a branch, turn `## [Unreleased]` in `CHANGELOG.md` into `## [X.Y.Z] - YYYY-MM-DD` (the next version after the latest release, by Semantic Versioning) and set every place listed in `AGENTS.md` › *Versioning* to `X.Y.Z`, in one commit. Merge it once CI is green.
2. Tag the release commit **`vX.Y.Z`, exactly the same version**, and push the tag.
3. Create the GitHub release from that tag, with the `CHANGELOG.md` entry as release notes. Mark it as a pre-release only for test versions.

**The Git tag and `APP_VERSION` must match.** Installs compare their `APP_VERSION` with the tag of the latest GitHub release to tell administrators that an update exists ([#9](https://github.com/apetitjean/mosaic-digest/issues/9)): a mismatch would make an up-to-date install believe it is out of date, or hide a real update.

## Licence

Mosaic is released under the [MIT licence](LICENSE). By contributing, you agree that your contribution is released under the same licence.
