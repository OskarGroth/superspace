// Light or dark: the system's appearance unless picked in Settings (or ?theme=light|dark|system),
// remembered per browser in localStorage (`superspace.theme`) and applied before first paint in index.html.

import { Store } from './state/store.ts';

export type ThemePreference = 'system' | 'light' | 'dark';
export type BackgroundStyle = 'contours' | 'depth' | 'quiet' | 'solid';
export type CompanionEyeColor =
  | 'glacier'
  | 'emerald'
  | 'violet'
  | 'rose'
  | 'amber'
  | 'cobalt'
  | 'frost';

export interface CompanionEyeColorOption {
  id: CompanionEyeColor;
  label: string;
  swatch: string;
}

export const COMPANION_EYE_COLORS: readonly CompanionEyeColorOption[] = [
  { id: 'glacier', label: 'Glacier', swatch: '#52c7fa' },
  { id: 'emerald', label: 'Emerald', swatch: '#33d69e' },
  { id: 'violet', label: 'Violet', swatch: '#9e75fa' },
  { id: 'rose', label: 'Rose', swatch: '#f57aa8' },
  { id: 'amber', label: 'Amber', swatch: '#f5b33d' },
  { id: 'cobalt', label: 'Cobalt', swatch: '#478afa' },
  { id: 'frost', label: 'Frost', swatch: '#ccd9eb' },
] as const;

const KEY = 'superspace.theme';
const BG_KEY = 'superspace.bg';
const EYE_COLOR_KEY = 'superspace.eyeColor';

export const themeStore = new Store<ThemePreference>('system');
export const backgroundStore = new Store<BackgroundStyle>('contours');
export const eyeColorStore = new Store<CompanionEyeColor>('glacier');

function isValidEyeColor(raw: string | null): raw is CompanionEyeColor {
  return COMPANION_EYE_COLORS.some((c) => c.id === raw);
}

function readStoredEyeColor(): CompanionEyeColor {
  try {
    const raw = localStorage.getItem(EYE_COLOR_KEY);
    if (isValidEyeColor(raw)) return raw;
  } catch {
    // Private mode: default to glacier.
  }
  return 'glacier';
}

function readStoredTheme(): ThemePreference {
  try {
    const raw = localStorage.getItem(KEY);
    if (raw === 'light' || raw === 'dark') return raw;
  } catch {
    // Private mode: default to system.
  }
  return 'system';
}

function readStoredBackground(): BackgroundStyle {
  try {
    const raw = localStorage.getItem(BG_KEY);
    if (raw === 'contours' || raw === 'depth' || raw === 'quiet' || raw === 'solid') return raw;
  } catch {
    // Private mode: default to contours.
  }
  return 'contours';
}

function applyToDocument(pref: ThemePreference): void {
  const root = document.documentElement;
  if (pref === 'light' || pref === 'dark') root.dataset.theme = pref;
  else delete root.dataset.theme;

  // Keep phone/browser status bar color in sync with explicit or system appearance.
  for (const meta of document.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]')) {
    if (pref === 'dark') {
      meta.content = '#111111';
    } else if (pref === 'light') {
      meta.content = '#f5f5f7';
    } else {
      const media = meta.getAttribute('media') ?? '';
      meta.content = media.includes('dark') ? '#111111' : '#f5f5f7';
    }
  }
}

/** Updates and persists the theme preference for this browser, applying it immediately. */
export function setTheme(pref: ThemePreference): void {
  try {
    if (pref === 'light' || pref === 'dark') localStorage.setItem(KEY, pref);
    else localStorage.removeItem(KEY);
  } catch {
    // Private mode: the choice lasts for this page only.
  }
  themeStore.set(pref);
  applyToDocument(pref);
}

/** Updates and persists the background style preference for this browser. */
export function setBackgroundStyle(style: BackgroundStyle): void {
  try {
    localStorage.setItem(BG_KEY, style);
  } catch {
    // Private mode: the choice lasts for this page only.
  }
  backgroundStore.set(style);
}

/** Updates and persists the Companion eye color preference for this browser. */
export function setCompanionEyeColor(color: CompanionEyeColor): void {
  try {
    if (color === 'glacier') localStorage.removeItem(EYE_COLOR_KEY);
    else localStorage.setItem(EYE_COLOR_KEY, color);
  } catch {
    // Private mode: the choice lasts for this page only.
  }
  eyeColorStore.set(color);
}

/** Initializes theme, background style, and Companion eye color from URL overrides or localStorage on app boot. */
export function applyTheme(): void {
  const params = new URLSearchParams(location.search);
  const askedEyeColor = params.get('eyeColor');
  if (isValidEyeColor(askedEyeColor)) {
    setCompanionEyeColor(askedEyeColor);
  } else {
    eyeColorStore.set(readStoredEyeColor());
  }

  const askedBg = params.get('bg');
  if (askedBg === 'contours' || askedBg === 'depth' || askedBg === 'quiet' || askedBg === 'solid') {
    setBackgroundStyle(askedBg);
  } else {
    backgroundStore.set(readStoredBackground());
  }

  const asked = params.get('theme');
  if (asked === 'light' || asked === 'dark' || asked === 'system') {
    setTheme(asked);
    return;
  }
  const stored = readStoredTheme();
  themeStore.set(stored);
  applyToDocument(stored);
}
