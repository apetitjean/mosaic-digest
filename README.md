# Mosaic website

This `gh-pages` branch holds the website of Mosaic, served by GitHub Pages at
<https://apetitjean.github.io/mosaic-digest/>.

It is a static site in two languages (plain HTML, CSS and a little JavaScript, no build step and
no external resources): `index.html` in English, `fr/index.html` in French. Both pages share
`assets/site.css`, `assets/site.js` and the screenshots in `assets/screens/`. Any change to the
text is made in both languages, in the same commit. The code of Mosaic itself
is on the `main` branch.

To preview it locally: `python3 -m http.server` in this folder, then open http://localhost:8000.

The version is in the first comment of both pages; changes are listed in `CHANGELOG.md`.
