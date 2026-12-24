# Maintaining the Macubernetes website

GitHub Pages serves the root of `gh-pages` directly. Edit `_src/home.html.in` to update the shared body. Use well-formed XML, Chinese text and the existing `data-en`, `data-alt`, `data-label` and `data-href` attributes for English. Keep FAQ questions in `summary` and answers in a plain `p` so both languages generate matching structured data.

Update the page metadata in `build.py` and the hand-curated links in `llms.txt` as needed. Update `RELEASE_VERSION` in `build.py`. Set the static links for both architectures to the verified public `.dmg` assets of the release shown on the homepage. These links support visitors with JavaScript disabled or without access to the GitHub API. When the API is available, the buttons can refresh their links from the specific tag shown on the homepage. Downloads, screenshots and version text stay on the same release. Upload `Macubernetes-<version>-macOS-arm64.dmg` and `Macubernetes-<version>-macOS-x86_64.dmg` to make both buttons download directly. If the API is unavailable or does not contain the expected asset, the static DMG link remains immediately available. Keep historical test results and signing information attributed to the tested version.

From the branch root, use Python 3.9 or later with no external packages.

```sh
python3 build.py
python3 build.py --check
python3 -m http.server 8000 --bind 127.0.0.1
```

Preview `/` and `/en/` with and without JavaScript. Commit the generated `index.html`, `en/index.html` and `sitemap.xml` with the source changes.

Publish standalone articles in `notes/<slug>/index.html`. Link them from the homepage and `llms.txt`. Run the same build to include them in the sitemap. Pages with an HTTP refresh redirect are excluded from the sitemap. When moving a note, keep its old URL working for bookmarked links and previously published downloads.
