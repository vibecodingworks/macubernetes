# Maintaining the Macubernetes website

GitHub Pages serves the root of `gh-pages` directly. Edit `_src/home.html.in` to update the shared body. Use well-formed XML, Chinese text and the existing `data-en`, `data-alt`, `data-label` and `data-href` attributes for English. Keep FAQ questions in `summary` and answers in a plain `p` so both languages generate matching structured data.

Update the page metadata in `build.py` and the hand-curated links in `llms.txt` as needed. For a release, review the version, DMG links, signing information, pinned test report and screenshots together. Keep historical test results attributed to the tested version.

From the branch root, use Python 3.9 or later with no external packages.

```sh
python3 build.py
python3 build.py --check
python3 -m http.server 8000 --bind 127.0.0.1
```

Preview `/` and `/en/` with and without JavaScript. Commit the generated `index.html`, `en/index.html` and `sitemap.xml` with the source changes.
