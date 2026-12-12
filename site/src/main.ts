import './styles.css';

const themeBtns = Array.from(document.querySelectorAll<HTMLButtonElement>('[data-theme-btn]'));
const themeColorMeta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');

const stageTabs = Array.from(document.querySelectorAll<HTMLButtonElement>('[data-stage-tab]'));
const stageImg = document.getElementById('stage-img') as HTMLImageElement | null;
const stageCaption = document.getElementById('stage-caption');
const stageFrame = document.getElementById('stage-frame');

let currentStageKey = 'constellation';

const STAGE_VIEWS: Record<string, { src: string; alt: string; caption: string; mobile?: boolean }> = {
  constellation: {
    src: '/hero-desktop.png',
    alt: 'Superspace workspace showing live multi-agent Constellation, rich Markdown, and floating composer',
    caption: 'Multi-agent Constellation — watch parallel workers, blind audits, and handoffs replay step by step.',
  },
  approval: {
    src: '/hero-approval.png',
    alt: 'Superspace explicit approval card floating over syntax-highlighted git diff',
    caption: 'Explicit optical glass approvals — high-risk shell commands lead with Deny over live syntax-highlighted diffs.',
  },
  multislot: {
    src: '/hero-multislot.png',
    alt: 'Superspace multi-slot workspace with Chat, Changes diff, and bounded PTY terminal side-by-side',
    caption: 'Multi-slot canvas — Chat, syntax-highlighted Changes, and a native PTY terminal side by side at 120Hz.',
  },
  light: {
    src: '/hero-daylight.png',
    alt: 'Superspace light appearance with Constellation Replay scrubber mid-run',
    caption: 'Full light and dark appearance parity — live-animated directly in the Metal compositor.',
  },
  mobile: {
    src: '/hero-mobile.png',
    alt: 'Superspace on iPhone Safari over Tailscale — full thread, 1-tap approvals, and local Metal Whisper dictation',
    caption: 'iPhone over Tailscale Serve — pair in two seconds via 60s QR code for approvals and local Whisper dictation.',
    mobile: true,
  },
};

function selectStage(key: string) {
  const view = STAGE_VIEWS[key];
  if (!view || !stageImg || !stageCaption || !stageFrame) return;
  currentStageKey = key;
  stageImg.src = view.src;
  stageImg.alt = view.alt;
  stageCaption.textContent = view.caption;
  stageFrame.classList.toggle('is-mobile-shot', Boolean(view.mobile));
  for (const btn of stageTabs) {
    const active = btn.dataset.stageTab === key;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-selected', active ? 'true' : 'false');
  }
}

for (const btn of stageTabs) {
  btn.addEventListener('click', () => {
    if (btn.dataset.stageTab) selectStage(btn.dataset.stageTab);
  });
}

const THEME_STORAGE_KEY = 'superspace-site-theme';

function readStoredTheme(): 'dark' | 'light' {
  try {
    return window.localStorage.getItem(THEME_STORAGE_KEY) === 'light' ? 'light' : 'dark';
  } catch {
    return 'dark';
  }
}

function applyTheme(theme: 'dark' | 'light', syncStage = false, persist = false) {
  document.documentElement.dataset.theme = theme;
  if (persist) {
    try {
      window.localStorage.setItem(THEME_STORAGE_KEY, theme);
    } catch {
      // ignore storage failures
    }
  }
  if (themeColorMeta) {
    themeColorMeta.content = theme === 'light' ? '#f5f6f8' : '#0b0b0e';
  }
  for (const btn of themeBtns) {
    const active = btn.dataset.themeBtn === theme;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-pressed', active ? 'true' : 'false');
  }
  if (syncStage) {
    if (theme === 'light' && currentStageKey === 'constellation') {
      selectStage('light');
    } else if (theme === 'dark' && currentStageKey === 'light') {
      selectStage('constellation');
    }
  }
}

for (const btn of themeBtns) {
  btn.addEventListener('click', () => {
    const target = btn.dataset.themeBtn === 'light' ? 'light' : 'dark';
    applyTheme(target, true, true);
  });
}

applyTheme(readStoredTheme(), true, false);

const COMMANDS: Record<string, { cmd: string; note: string }> = {
  demo: {
    cmd: 'git clone https://github.com/OskarGroth/superspace.git && cd superspace && npm i && npm run demo',
    note: 'Synthetic sessions only — touches zero real ~/.claude or ~/.codex files.',
  },
  install: {
    cmd: 'git clone https://github.com/OskarGroth/superspace.git && cd superspace && npm i && node tools/service.ts install',
    note: 'Installs local Mac background host (then enable Tailscale Serve for remote iPhone access).',
  },
  macos: {
    cmd: './apps/macos/bundle-app.sh && open apps/macos/dist/Superspace.app',
    note: 'Compiles and signs the pure-Metal 120Hz Superspace.app with zero-copy Chromium IOSurface support.',
  },
};

for (const block of Array.from(document.querySelectorAll<HTMLElement>('[data-cmd-block]'))) {
  const tabs = Array.from(block.querySelectorAll<HTMLButtonElement>('[data-cmd-tab]'));
  const codeEl = block.querySelector<HTMLElement>('[data-cmd-text]');
  const noteEl = block.querySelector<HTMLElement>('[data-cmd-note]');
  const copyBtn = block.querySelector<HTMLButtonElement>('[data-cmd-copy]');
  let currentKey = 'demo';
  let copyTimer: number | undefined;

  const setTab = (key: string) => {
    const entry = COMMANDS[key];
    if (!entry || !codeEl) return;
    currentKey = key;
    codeEl.textContent = entry.cmd;
    if (noteEl) noteEl.textContent = entry.note;
    for (const t of tabs) {
      const active = t.dataset.cmdTab === key;
      t.classList.toggle('active', active);
      t.setAttribute('aria-selected', active ? 'true' : 'false');
    }
  };

  for (const t of tabs) {
    t.addEventListener('click', () => {
      if (t.dataset.cmdTab) setTab(t.dataset.cmdTab);
    });
  }

  copyBtn?.addEventListener('click', async () => {
    const text = COMMANDS[currentKey]?.cmd;
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      ta.remove();
    }
    copyBtn.textContent = 'Copied';
    if (copyTimer) window.clearTimeout(copyTimer);
    copyTimer = window.setTimeout(() => {
      copyBtn.textContent = 'Copy';
    }, 1500);
  });

  setTab('demo');
}
