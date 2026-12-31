# Changelog — Mosaic website

## [1.2.3] - 2026-12-31 — Timings measured again

- Fast mode: about 8 minutes for 100 items instead of 16, measured on 36 newsletters (23 to 31 December)
  since Ollama no longer takes every logical core it is given. Default mode: about 18 minutes instead
  of 39, an estimate, marked as such, since it was not measured again.
- "15 to 40 minutes" per newsletter becomes 2 to 12 minutes in fast mode, in the list and the FAQ.
- The note under the table says why the earlier timings were longer.

## [1.2.2] - 2026-12-30 — Feed catalogue (Mosaic 1.9.0)

- FAQ on privacy: the feed catalogue is listed among the optional connections (GitHub for the list of
  Kagi News, then the sites of a topic when it is opened).
- FAQ on sources: the catalogue, its two lists and their sizes. To be published with Mosaic 1.9.0.

## [1.2.1] - 2026-12-29 — Claims in line with what Mosaic does (#18)

- FAQ on privacy: every outgoing connection is listed, those always made (feeds, e-mail, daily check for
  a new version, with how to turn it off) and the optional ones. Matches Mosaic 1.8.4.
- Figures: said to come from the author's own installation, not independently verified.

## [1.2.0] - 2026-12-19 — Whole newsletters, same zoom for both readers

- Both demo newsletters are now captured whole, at the same zoom (760 px window: Léa's was
  captured narrower before, so her text looked bigger), as WebP: `assets/screens/en-newsletter.webp`
  (Alex) and `fr-newsletter.webp` (Léa). The PNGs are kept, cropped to the top, for link previews
  (`og:image`).
- The newsletter in the hero frame scrolls, with a "scroll to read the whole newsletter" hint that
  fades once the reader scrolls.
- The reader cards (taller: 470 px) and the gallery show "See the whole newsletter" over a fade.
- The lightbox shows a tall image at a readable width (760 px at most) and scrolls it, back to the
  top at each image, instead of shrinking it to the screen height.

## [1.1.1] - 2026-12-19 — New screenshot of Léa's newsletter

- `assets/screens/fr-newsletter.png` replaced: the old one showed three ESPHome release entries
  (one a beta) in the Home Automation section. The new one comes from Mosaic 1.1.0 (no release
  feeds, videos held to the score threshold, no duplicates) and shows a YouTube video; for the
  framing, the Home Automation section was moved first and the capture is cropped.

## [1.1.0] - 2026-12-19 — French version, reworked texts, FAQ

- French page at `/fr/`, adapted rather than translated word for word: Léa's profile first,
  French screenshots by default, French typography (non-breaking spaces).
- "EN · FR" switcher in the navigation bar, also visible on phones; it opens the other language
  at the section being read. English stays the default: no automatic redirect.
- `hreflang` links between the two pages; absolute `og:image` for link previews.
- Style and script moved to `assets/site.css` and `assets/site.js`, shared by both pages.
- Phones: the timing table and the four-card grids no longer overflow the screen.
- Texts reworked on both pages after a full review:
  - new hero text (nobody can read or watch everything), written for the person who installs
    Mosaic; family and friends come later, as a bonus;
  - figures from six months of production: 900+ newsletters, 52,000+ items scored, 224 sources,
    315 hours of AI computing;
  - the cloud trade-off is stated plainly: the provider receives the items and the description;
  - any newsletter language; no time limit implied on the de-duplication;
  - timing table normalised to 100 items, with a note that other hardware can be faster or
    slower; 15 to 40 minutes per extra reader;
  - cloud cost simplified to one current model: less than half a cent per newsletter
    (in euros on the French page);
  - install block shows the server's IP address or `localhost`; "Automated install" card
    explains who it is for;
  - "Contribute" keeps only the link to the roadmap (the four cards suggested unbuilt features).
- New FAQ of 11 questions (cost, hardware, GPU, Apple Silicon Mac, VPS, data, sources,
  AI mistakes…), in collapsible blocks without script; "FAQ" and "Contribute" added to the menu.

## [1.0.0] - 2026-12-18 — first version

- Single page presenting Mosaic: the personal news watch, local or cloud AI, multi-reader use,
  how it works, screenshots in English and French with an image viewer, real timings on a CPU
  (116 newsletters measured, memory use), cloud cost on OpenRouter, the setup wizard, mail
  servers, features, quality, and code contributions.
- Dark theme matching the newsletter; responsive; no external resources.
