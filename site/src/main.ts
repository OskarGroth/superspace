import './styles.css';

// Theme parity: Dark Obsidian default + Nordic Daylight live toggle
const themeBtns = Array.from(document.querySelectorAll<HTMLButtonElement>('[data-theme-btn]'));
const themeColorMeta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]');

// Interactive Hero Surface Switcher
const stageTabs = Array.from(document.querySelectorAll<HTMLButtonElement>('[data-stage-tab]'));
const stageImg = document.getElementById('stage-img') as HTMLImageElement | null;
const stageCaption = document.getElementById('stage-caption');
const stageFrame = document.getElementById('stage-frame');

let currentStageKey = 'constellation';

const STAGE_VIEWS: Record<string, { src: string; alt: string; caption: string; mobile?: boolean }> = {
  constellation: {
    src: '/hero-desktop.png',
    alt: 'Superspace native macOS Metal app — live Constellation multi-agent orb topology, rich Markdown, and Liquid Glass Sky Capsule',
    caption: 'Live 120Hz Constellation — 3D Glassen Orbs, Goal contracts, and step-by-step handoff replay.',
  },
  approval: {
    src: '/hero-approval.png',
    alt: 'Superspace native Apple Liquid Glass approval card floating over live syntax-highlighted git diff',
    caption: 'Explicit Apple Liquid Glass approvals — high-risk shell commands lead with Deny over live diffs.',
  },
  daylight: {
    src: '/hero-daylight.png',
    alt: 'Superspace Nordic Daylight theme with Constellation Replay scrubber mid-run',
    caption: 'Nordic Daylight parity — full light-theme craft with step-by-step Constellation Replay.',
  },
  multislot: {
    src: '/hero-multislot.png',
    alt: 'Superspace multi-slot open canvas with Chat, Changes diff, and bounded native PTY Terminal side-by-side',
    caption: 'Open-canvas multi-slot stage — Chat, syntax-highlighted Changes, and a bounded native PTY terminal at 120Hz.',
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

function applyTheme(theme: 'dark' | 'light', syncStage = false) {
  document.documentElement.dataset.theme = theme;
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
      selectStage('daylight');
    } else if (theme === 'dark' && currentStageKey === 'daylight') {
      selectStage('constellation');
    }
  }
}

for (const btn of themeBtns) {
  btn.addEventListener('click', () => {
    const target = btn.dataset.themeBtn === 'light' ? 'light' : 'dark';
    applyTheme(target, true);
  });
}

applyTheme('dark', false);

// Interactive Quickstart Command Tabs + Copy Button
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
    note: 'Compiles and signs the native 120Hz Swift + Metal Superspace.app with zero-copy Chromium IOSurface support.',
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
