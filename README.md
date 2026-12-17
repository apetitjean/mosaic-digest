# Mosaic website

This `gh-pages` branch holds the website of Mosaic, served by GitHub Pages at
<https://apetitjean.github.io/mosaic-digest/>.

It is a single static page (`index.html`, plain HTML, CSS and a little JavaScript, no build step
and no external resources) with its screenshots in `assets/screens/`. The code of Mosaic itself
is on the `main` branch.

To preview it locally: `python3 -m http.server` in this folder, then open http://localhost:8000.

The version is in the first comment of `index.html`; changes are listed in `CHANGELOG.md`.
