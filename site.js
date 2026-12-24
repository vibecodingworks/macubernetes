(() => {
  const one = selector => document.querySelector(selector);
  const all = selector => Array.from(document.querySelectorAll(selector));
  const header = one('.topbar');
  const menu = one('#menu');
  const language = one('#language');
  const viewer = one('#viewer');
  const canvas = one('.canvas');
  const large = one('#large');
  const zoom = one('#zoom');
  const english = document.documentElement.lang === 'en';
  const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');

  const downloadLinks = all('[data-download-arch]');
  async function updateDownloadLinks() {
    const releases = 'https://api.github.com/repos/vibecodingworks/macubernetes/releases';
    const signal = AbortSignal.timeout(5000);
    let response = await fetch(`${releases}/latest`, { signal });
    if (response.status === 404) {
      // GitHub Latest excludes pre-releases. Use the newest public release until there is a stable one.
      response = await fetch(`${releases}?per_page=1`, { signal });
    }
    if (!response.ok) return;
    const data = await response.json();
    const release = Array.isArray(data) ? data[0] : data;
    if (!release) return;

    one('#release-notes').href = release.html_url;
    one('#download-prerelease').hidden = !release.prerelease;
    for (const link of downloadLinks) {
      const suffix = `-macOS-${link.dataset.downloadArch}.dmg`;
      const asset = release.assets.find(asset => asset.state === 'uploaded'
        && asset.name.startsWith('Macubernetes-') && asset.name.endsWith(suffix));
      link.href = asset?.browser_download_url ?? release.html_url;
    }
  }

  let pendingDownloads = updateDownloadLinks().catch(() => {
    // Keep the GitHub release links if the API is unreachable.
  }).finally(() => { pendingDownloads = null; });
  for (const link of downloadLinks) {
    link.addEventListener('click', async event => {
      if (!pendingDownloads || event.defaultPrevented || event.button !== 0
          || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      await pendingDownloads;
      location.assign(link.href);
    });
  }

  function onScroll() {
    header.classList.toggle('solid', scrollY > 14);
  }
  onScroll();
  window.addEventListener('scroll', onScroll, { passive: true });

  function setMenu(open) {
    header.classList.toggle('open', open);
    menu.setAttribute('aria-expanded', String(open));
  }
  menu.hidden = false;
  menu.addEventListener('click', () => setMenu(!header.classList.contains('open')));
  document.addEventListener('click', event => {
    if (!header.contains(event.target) || event.target.closest('a')) setMenu(false);
  });
  document.addEventListener('focusin', event => {
    if (!header.contains(event.target)) setMenu(false);
  });
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && header.classList.contains('open')) {
      setMenu(false);
      menu.focus();
    }
  });
  matchMedia('(max-width: 720px)').addEventListener('change', () => setMenu(false));

  // Keep the same section when following the link to the other language.
  function syncSection() {
    language.hash = location.hash;
    const id = location.hash.slice(1);
    const target = document.getElementById(id === 'offline-pods' ? 'snapshot' : id);
    if (target?.matches('.questions details')) target.open = true;
    if (id === 'offline-pods') target?.scrollIntoView();
  }
  syncSection();
  window.addEventListener('hashchange', syncSection);

  for (const button of all('.enlarge')) {
    const prefix = english ? 'Enlarge screenshot: ' : '放大截图，';
    button.setAttribute('aria-label', prefix + button.querySelector('img').alt);
  }

  function setupSwitch(container, key, panels) {
    const controls = one(container);
    controls.hidden = false;
    const buttons = Array.from(controls.querySelectorAll('button'));
    function select(active) {
      for (const button of buttons) button.setAttribute('aria-pressed', String(button === active));
      for (const attr of panels) {
        for (const panel of all('[data-' + attr + ']')) {
          const show = panel.getAttribute('data-' + attr) === active.dataset[key];
          panel.hidden = !show;
          if (show && panel.matches('button') && !reduceMotion.matches) {
            panel.animate([{ opacity: .8 }, { opacity: 1 }], { duration: 180 });
          }
        }
      }
    }
    buttons.forEach((button, index) => {
      button.addEventListener('click', () => select(button));
      button.addEventListener('keydown', event => {
        const next = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: buttons.length - 1 }[event.key];
        if (typeof next !== 'number') return;
        event.preventDefault();
        const adjacent = buttons[(next + buttons.length) % buttons.length];
        adjacent.focus({preventScroll: true});
        select(adjacent);
      });
    });
  }
  setupSwitch('.segmented', 'shot', ['view', 'caption']);
  setupSwitch('.rollout .switcher', 'rollout', ['rollout-view']);
  setupSwitch('.import-controls', 'import', ['import-view']);
  setupSwitch('.edit-controls', 'edit', ['edit-view']);
  setupSwitch('.pref-controls', 'pref', ['pref-view']);

  // On a phone, open wide screenshots at the tapped column. Size independently of image decode timing.
  function zoomTo(active, x = .5, y = .5) {
    viewer.classList.toggle('zoomed', active);
    zoom.setAttribute('aria-label', active ? (english ? 'Fit to screen' : '适应屏幕') : (english ? 'Zoom in' : '放大截图'));
    if (active) {
      canvas.scrollLeft = x * large.offsetWidth - canvas.clientWidth / 2;
      canvas.scrollTop = y * large.offsetHeight - canvas.clientHeight / 2;
    } else {
      canvas.scrollTo(0, 0);
    }
  }
  for (const button of all('.enlarge')) {
    button.addEventListener('click', event => {
      const img = button.querySelector('img');
      const bounds = img.getBoundingClientRect();
      const directTap = event.detail && event.target === img;
      const focusX = directTap ? (event.clientX - bounds.x) / bounds.width : .31;
      const focusY = directTap ? (event.clientY - bounds.y) / bounds.height : .29;
      large.width = img.getAttribute('width');
      large.height = img.getAttribute('height');
      large.src = img.src;
      large.alt = img.alt;
      one('#viewer-title').textContent = img.alt;
      viewer.showModal();
      zoomTo(false);
      const logicalWidth = Number(img.getAttribute('width'));
      const nativeWidth = img.naturalWidth || logicalWidth;
      const width = Math.max(logicalWidth, Math.min(nativeWidth, canvas.clientWidth * .95) * 1.6);
      large.style.setProperty('--zoom-width', width + 'px');
      if (canvas.clientWidth <= 720) {
        // Start at the prompt so narrow screens show the beginning of each command.
        if (button.closest('.shell')) zoomTo(true, 0, 0);
        else if (logicalWidth > 1000) zoomTo(true, focusX, focusY);
      }
    });
  }
  zoom.addEventListener('click', () => zoomTo(!viewer.classList.contains('zoomed')));
  canvas.addEventListener('click', event => {
    if (event.target === large) {
      zoomTo(!viewer.classList.contains('zoomed'), event.offsetX / large.clientWidth, event.offsetY / large.clientHeight);
    } else viewer.close();
  });
  one('#dismiss').addEventListener('click', () => viewer.close());
  viewer.addEventListener('close', () => {
    large.removeAttribute('src');
    viewer.classList.remove('zoomed');
  });
})();
