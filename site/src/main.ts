import './styles.css';
import { mountContoursHero } from './contours.ts';

const canvas = document.getElementById('hero-contours') as HTMLCanvasElement | null;
if (canvas) {
  mountContoursHero(canvas);
}

// Interactive Hero Surface Switcher (Mac App / 2s QR Pairing / iPhone over Tailscale)
const stageTabs = Array.from(document.querySelectorAll<HTMLButtonElement>('[data-stage-tab]'));
const stageImg = document.getElementById('stage-img') as HTMLImageElement | null;
const stageCaption = document.getElementById('stage-caption');
const stageFrame = document.getElementById('stage-frame');

const STAGE_VIEWS: Record<string, { src: string; alt: string; caption: string; mobile?: boolean }> = {
  desktop: {
    src: '/hero-desktop.png',
    alt: 'Superspace macOS Desktop App — frameless quiet obsidian canvas with live Contours relief and explicit approval card',
    caption: 'Superspace.app on macOS — frameless calm studio window, live surface, explicit Bash approval card, and Dock/Tray badges.',
  },
  qr: {
    src: '/hero-qr.png',
    alt: 'Superspace Settings — single-use 60-second QR code and 6-digit pairing code for iPhone over Tailscale',
    caption: 'Settings → Pair a device — point your iPhone Camera at a single-use 60-second QR code. Permanent keys stay off QR links.',
  },
  mobile: {
    src: '/hero-mobile.png',
    alt: 'Superspace on iPhone Safari over Tailscale — full thread, approvals, and local Metal Whisper dictation',
    caption: 'iPhone over Tailscale Serve — full threads, 1-tap approvals, and local Metal Whisper dictation with zero cloud relays.',
    mobile: true,
  },
};

function selectStage(key: string) {
  const view = STAGE_VIEWS[key];
  if (!view || !stageImg || !stageCaption || !stageFrame) return;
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

// Interactive Quickstart Command Tabs + Copy Button (synced across Hero and Footer blocks)
const COMMANDS: Record<string, { cmd: string; note: string }> = {
  demo: {
    cmd: 'git clone https://github.com/OskarGroth/superspace.git && cd superspace && npm i && npm run demo',
    note: 'Synthetic sessions only — touches zero real ~/.claude or ~/.codex files.',
  },
  install: {
    cmd: 'git clone https://github.com/OskarGroth/superspace.git && cd superspace && npm i && node tools/service.ts install',
    note: 'Installs local Mac background host (then enable Tailscale Serve for remote iPhone access).',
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
      // Fallback copy for non-HTTPS local preview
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
    copyBtn.classList.add('copied');
    if (copyTimer) window.clearTimeout(copyTimer);
    copyTimer = window.setTimeout(() => {
      copyBtn.textContent = 'Copy';
      copyBtn.classList.remove('copied');
    }, 1500);
  });

  setTab('demo');
}
