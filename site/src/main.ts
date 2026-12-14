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
    alt: 'Superspace pure-Metal workspace with multi-agent Constellation over Obsidian Fold, rich Markdown, and Ari Companion Orb',
    caption: 'Multi-agent Constellation over living Obsidian Fold shaders, with parallel workers, blind audits, and step-by-step replay.',
  },
  ari: {
    src: '/hero-ari.png',
    alt: 'Ari Companion Orb above a floating Decision Card in Voice Mode',
    caption: 'Ari, your default customizable Companion Orb, with full-duplex local voice and floating Decision Cards.',
  },
  swiftui: {
    src: '/hero-swiftui.png',
    alt: 'Live compiled SwiftUI #Preview running inside a sandbox beside the chat thread',
    caption: 'Live SwiftUI #Preview and embedded iOS Simulator running inside a strict sandbox right beside your thread.',
  },
  approval: {
    src: '/hero-approval.png',
    alt: 'Flow Focus mode presenting a single agent decision over living Obsidian Fold',
    caption: 'Adaptive Flow surfaces the single decision that matters now, keeping approvals explicit and the canvas uncluttered.',
  },
  multislot: {
    src: '/hero-multislot.png',
    alt: 'Superspace multi-slot workspace with Chat, multi-file Changes diff, and native terminal',
    caption: 'Multi-slot open canvas combining Chat, syntax-highlighted multi-file Changes, and a native terminal at 120Hz.',
  },
  light: {
    src: '/hero-daylight.png',
    alt: 'Superspace Light Opal appearance with Opal Horizon backdrop and Constellation Replay scrubber mid-run',
    caption: 'Full Dark Obsidian and Light Opal parity rendered directly on Metal with pearlescent Opal Horizon optics.',
  },
  mobile: {
    src: '/hero-mobile.png',
    alt: 'Superspace on iPhone Safari over Tailscale with full thread, 1-tap approvals, and local Metal Whisper dictation',
    caption: 'iPhone over private Tailscale Serve, paired in two seconds via 60s QR code for approvals and local Whisper dictation.',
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
    themeColorMeta.content = theme === 'light' ? '#f4f5f7' : '#07080a';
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
    note: 'Compiles and signs the native 120Hz Metal Superspace.app.',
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

// Ari Companion Orb showcase video controls (autoplay muted by default; 1-click unmute for live Ari voice)
const ariVideo = document.getElementById('ari-video') as HTMLVideoElement | null;
const ariSoundBtn = document.getElementById('ari-sound-btn') as HTMLButtonElement | null;
const ariPlayBtn = document.getElementById('ari-play-btn') as HTMLButtonElement | null;

if (ariVideo && ariSoundBtn && ariPlayBtn) {
  const syncAriControls = () => {
    const soundOn = !ariVideo.muted;
    ariSoundBtn.textContent = soundOn ? 'Sound on' : 'Sound off';
    ariSoundBtn.setAttribute('aria-pressed', soundOn ? 'true' : 'false');
    const paused = ariVideo.paused;
    ariPlayBtn.textContent = paused ? 'Play' : 'Pause';
    ariPlayBtn.setAttribute('aria-pressed', paused ? 'true' : 'false');
  };

  ariSoundBtn.addEventListener('click', () => {
    ariVideo.muted = !ariVideo.muted;
    if (!ariVideo.muted) {
      if (ariVideo.currentTime > 36) ariVideo.currentTime = 0;
      void ariVideo.play().catch(() => {});
    }
    syncAriControls();
  });

  ariPlayBtn.addEventListener('click', () => {
    if (ariVideo.paused) {
      void ariVideo.play().catch(() => {});
    } else {
      ariVideo.pause();
    }
    syncAriControls();
  });

  ariVideo.addEventListener('play', syncAriControls);
  ariVideo.addEventListener('pause', syncAriControls);
  syncAriControls();
}
