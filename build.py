"""Generate the static GitHub Pages files with Python 3.9+ (standard library)."""
import argparse
import json
from html import escape
from pathlib import Path
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parent
SITE = 'https://vibecodingworks.github.io/macubernetes/'
REPO = 'https://github.com/vibecodingworks/macubernetes'
RELEASE_VERSION = '0.4.5'
RELEASE_BUILD = 19
GALLERY = f'assets/build-{RELEASE_BUILD}/'
PAGES = {'zh-CN': '', 'en': 'en/'}
COPY = {
    'zh-CN': (
        'Macubernetes · 为 K8s 驾驶员打造的原生 macOS Kubernetes 客户端',
        'Macubernetes 是一款用 SwiftUI 和 AppKit 打造的原生 macOS Kubernetes 图形客户端。按健康状态筛选 Pod，跨集群对比和编辑 YAML，用终端和实时日志验证发布。自定义工作区、资源状态、YAML 和日志配色，通过 JSON 分享主题。',
        'Macubernetes 的 Pod 状态列表与潮汐主题的浅色和深色预览',
    ),
    'en': (
        'Macubernetes · A fast, native Kubernetes GUI for macOS',
        'A fast, fluid Kubernetes GUI for macOS, built with SwiftUI and AppKit. Filter Pods by health, compare YAML across clusters, check logs and share custom themes.',
        'Macubernetes Pod status table and the Ocean theme in light and dark modes',
    ),
}


def localize(lang):
    template = (ROOT / '_src/home.html.in').read_text(encoding='utf-8')
    body = ET.fromstring(template.replace('{{version}}', RELEASE_VERSION)
                        .replace('{{build}}', str(RELEASE_BUILD))
                        .replace('{{anchor}}', RELEASE_VERSION.replace('.', '')))
    for node in body.iter():
        text = node.attrib.pop('data-en', None)
        if lang == 'en' and text is not None:
            node.text = text
        for key, attr in [('data-alt', 'alt'), ('data-label', 'aria-label'), ('data-href', 'href')]:
            value = node.attrib.pop(key, None)
            if lang == 'en' and value:
                node.set(attr, value)
                if attr == 'href':
                    node.set('hreflang', 'en')
        src = node.get('src', '')
        if src.startswith('assets/') and src != 'assets/Macubernetes-Apple-Helm.png':
            if not src.startswith(GALLERY) or not (ROOT / src).is_file():
                raise ValueError(f'Expected a build {RELEASE_BUILD} screenshot for {src}')
        if lang == 'en' and src.startswith('assets/'):
            node.set('src', '../' + node.get('src'))
        if lang == 'en' and node.get('href') == 'llms.txt':
            node.set('href', '../llms.txt')
    if lang == 'en':
        switch = body.find(".//*[@id='language']")
        switch.attrib.update(href='../', hreflang='zh-CN', lang='zh-CN',
                             title='切换到中文', **{'aria-label': '切换到中文'})
        switch.find('span').text = '中文'
    ids = [node.get('id') for node in body.iter() if node.get('id')]
    if len(ids) != len(set(ids)):
        raise ValueError('Duplicate HTML id')
    for node in body.iter():
        href = node.get('href', '')
        if href.startswith('#') and href[1:] not in ids + ['top']:
            raise ValueError(f'Missing target {href}')
    return body


def structured_data(body, url, description):
    release = f'{REPO}/releases'
    notes_url = f'{release}/tag/v{RELEASE_VERSION}'
    expected_downloads = {arch: f'{release}/download/v{RELEASE_VERSION}/Macubernetes-{RELEASE_VERSION}-macOS-{arch}.dmg'
                          for arch in ['arm64', 'x86_64']}
    downloads = [a for a in body.iter('a') if 'data-download-arch' in a.attrib]
    actual_downloads = {a.get('data-download-arch'): a.get('href') for a in downloads}
    release_notes = body.find(".//*[@id='release-notes']")
    if (len(downloads) != len(expected_downloads) or actual_downloads != expected_downloads
            or release_notes is None or release_notes.get('href') != notes_url
            or release_notes.get('data-release-tag') != f'v{RELEASE_VERSION}'):
        raise ValueError(f'The homepage must link to the public release and both DMGs for {RELEASE_VERSION}')
    app = {
        '@type': 'SoftwareApplication', '@id': SITE + '#app', 'name': 'Macubernetes',
        'url': SITE, 'sameAs': REPO, 'description': description,
        'applicationCategory': 'DeveloperApplication', 'operatingSystem': 'macOS 15+',
        'softwareVersion': RELEASE_VERSION, 'downloadUrl': notes_url, 'releaseNotes': notes_url,
        'image': SITE + 'assets/Macubernetes-Apple-Helm.png',
        'screenshot': SITE + GALLERY + 'online.png',
    }
    questions = [{
        '@type': 'Question', 'url': url + '#' + item.get('id'),
        'name': item.findtext('summary'),
        'acceptedAnswer': {'@type': 'Answer', 'text': item.findtext('p')},
    } for item in body.findall(".//*[@id='faq']//details")]
    faq = {'@type': 'FAQPage', '@id': url + '#faq', 'about': {'@id': app['@id']},
           'mainEntity': questions}
    return json.dumps({'@context': 'https://schema.org', '@graph': [app, faq]},
                      ensure_ascii=False, indent=2).replace('<', r'\u003c')


def page(lang):
    url = SITE + PAGES[lang]
    prefix = '../' if lang == 'en' else ''
    body = localize(lang)
    title, description, alt = COPY[lang]
    schema = structured_data(body, url, description)
    title, description, alt = map(escape, (title, description, alt))
    preview = GALLERY + 'share-' + lang[:2] + '.png'
    if not (ROOT / preview).is_file():
        raise ValueError(f'Missing preview image {preview}')
    image = SITE + preview
    locale, other = ('en_US', 'zh_CN') if lang == 'en' else ('zh_CN', 'en_US')
    return f'''<!doctype html>
<!-- Generated by build.py from _src/home.html.in. -->
<html lang="{lang}" id="top">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
  <title>{title}</title>
  <meta name="description" content="{description}">
  <meta name="theme-color" content="#f5faff">
  <link rel="canonical" href="{url}">
  <link rel="alternate" hreflang="zh-CN" href="{SITE}">
  <link rel="alternate" hreflang="en" href="{SITE}en/">
  <link rel="alternate" hreflang="x-default" href="{SITE}">
  <link rel="sitemap" type="application/xml" href="{SITE}sitemap.xml">
  <meta property="og:type" content="website">
  <meta property="og:site_name" content="Macubernetes">
  <meta property="og:url" content="{url}">
  <meta property="og:title" content="{title}">
  <meta property="og:description" content="{description}">
  <meta property="og:locale" content="{locale}">
  <meta property="og:locale:alternate" content="{other}">
  <meta property="og:image" content="{image}">
  <meta property="og:image:alt" content="{alt}">
  <meta property="og:image:width" content="1200">
  <meta property="og:image:height" content="630">
  <meta name="twitter:card" content="summary_large_image">
  <meta name="twitter:image" content="{image}">
  <meta name="twitter:image:alt" content="{alt}">
  <link rel="icon" type="image/png" href="{prefix}assets/Macubernetes-Apple-Helm.png">
  <link rel="apple-touch-icon" href="{prefix}assets/Macubernetes-Apple-Helm.png">
  <link rel="stylesheet" href="{prefix}style.css?v=workspace{RELEASE_BUILD}">
  <script src="{prefix}site.js?v=workspace{RELEASE_BUILD}" defer></script>
  <script type="application/ld+json">
{schema}
  </script>
</head>
{ET.tostring(body, encoding='unicode', method='html')}
</html>
'''


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='fail on stale generated files')
    args = parser.parse_args()
    outputs = {path + 'index.html': page(lang) for lang, path in PAGES.items()}
    sitemap = ET.Element('urlset', xmlns='http://www.sitemaps.org/schemas/sitemap/0.9')
    notes = sorted(path.parent.relative_to(ROOT).as_posix() + '/'
                   for path in (ROOT / 'notes').glob('*/index.html')
                   if 'http-equiv="refresh"' not in path.read_text(encoding='utf-8').lower())
    for path in [*PAGES.values(), *notes]:
        ET.SubElement(ET.SubElement(sitemap, 'url'), 'loc').text = SITE + path
    ET.indent(sitemap)
    outputs['sitemap.xml'] = ET.tostring(sitemap, encoding='unicode') + '\n'
    for name, content in outputs.items():
        dest = ROOT / name
        if args.check:
            if not dest.is_file() or dest.read_text(encoding='utf-8') != content:
                raise SystemExit(f'Stale {name}. Run python3 build.py')
        else:
            dest.parent.mkdir(exist_ok=True, parents=True)
            dest.write_text(content, encoding='utf-8')


if __name__ == '__main__':
    main()
