# Contributing to Mosaic

Thank you for your interest in Mosaic. Code contributions are the most useful: pick an item from the [roadmap](ROADMAP.md) or an [open issue](https://github.com/apetitjean/mosaic-digest/issues), discuss it in an issue first, then send a pull request.

**Where each rule lives** (each one is written in a single place, the others link to it):

| Topic | Reference |
|---|---|
| How to contribute, pull requests, releases | this file |
| Architecture, critical invariants, coding conventions, versioning, checks before committing | [`CLAUDE.md`](CLAUDE.md), for humans and every AI agent despite its name |
| Entry point for AI agents (reading order) | [`AGENTS.md`](AGENTS.md) |
| Installation, configuration, testing without sending e-mail | [`README.md`](README.md) |

## Ways to contribute

- **Report a bug**: open an issue with what happened, what you expected, the steps to reproduce, your Mosaic version (shown in the interface footer) and the relevant lines of the log (Logs page). Remove any personal data: e-mail addresses, reader descriptions, server addresses.
- **Suggest an improvement**: open an issue describing the need before writing code, so we can agree on the approach.
- **Suggest a source** (RSS feed or YouTube channel) for the starting catalogue: open an issue with its name, address, language and topic.
- **Send a pull request**: see below.

## Pull requests

1. Install Mosaic for development as described in the [README](README.md) (Docker Compose, *Testing without sending e-mail*).
2. Read [`CLAUDE.md`](CLAUDE.md) before changing the code: the *Open source constraints*, the *Critical invariants* and the *Conventions* apply to every contribution.
3. Work on one branch per change, one topic per pull request.
4. Before opening the pull request, check that:
   - [ ] the *Checks before committing* of `CLAUDE.md` pass;
   - [ ] the version, `CHANGELOG.md` and the docs are updated as `CLAUDE.md` › *Versioning* requires;
   - [ ] the change was tried without sending e-mail, and the log checked.

Continuous integration runs the same checks on every push (`.github/workflows/ci.yml`), plus the Docker builds and a secret scan.

## Releasing (maintainers)

1. Check that every place listed in `CLAUDE.md` › *Versioning* carries the new version `X.Y.Z`, and that CI is green on `main`.
2. Tag the release commit **`vX.Y.Z`, exactly the same version**, and push the tag.
3. Create the GitHub release from that tag, with the `CHANGELOG.md` entry as release notes. Mark it as a pre-release only for test versions.

**The Git tag and `APP_VERSION` must match.** Installs compare their `APP_VERSION` with the tag of the latest GitHub release to tell administrators that an update exists ([#9](https://github.com/apetitjean/mosaic-digest/issues/9)): a mismatch would make an up-to-date install believe it is out of date, or hide a real update.

## Licence

Mosaic is released under the [MIT licence](LICENSE). By contributing, you agree that your contribution is released under the same licence.
