// Light or dark: the system's appearance unless picked in Settings (or ?theme=light|dark|system),
// remembered per browser in localStorage (`superspace.theme`) and applied before first paint in index.html.

import { Store } from './state/store.ts';

export type ThemePreference = 'system' | 'light' | 'dark';
export type BackgroundStyle = 'depth' | 'quiet' | 'solid';
export type CompanionEyeColor =
  | 'glacier'
  | 'emerald'
  | 'violet'
  | 'rose'
  | 'amber'
  | 'cobalt'
  | 'frost';
export type CompanionVesselFinish = 'obsidian' | 'mercury' | 'quartz' | 'bronze';
export type CompanionExpressivity = 'quiet' | 'balanced' | 'playful';
export type OrbIdleStyle = 'eyes' | 'horizon' | 'eclipse';
export type CompanionPresetId =
  | 'obsidianCalm'
  | 'mercuryPlayful'
  | 'quartzMinimal'
  | 'bronzeStudio';

export interface CompanionEyeColorOption {
  id: CompanionEyeColor;
  label: string;
  swatch: string;
}

export interface CompanionVesselFinishOption {
  id: CompanionVesselFinish;
  label: string;
  swatch: string;
  description: string;
}

export interface CompanionExpressivityOption {
  id: CompanionExpressivity;
  label: string;
  description: string;
}

export interface CompanionIdleStyleOption {
  id: OrbIdleStyle;
  label: string;
  description: string;
}

export interface CompanionPreset {
  id: CompanionPresetId;
  label: string;
  description: string;
  vessel: CompanionVesselFinish;
  idleStyle: OrbIdleStyle;
  expressivity: CompanionExpressivity;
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

export const COMPANION_VESSEL_FINISHES: readonly CompanionVesselFinishOption[] = [
  { id: 'obsidian', label: 'Obsidian', swatch: '#2e3038', description: 'Smoked dark glass sphere' },
  { id: 'mercury', label: 'Mercury', swatch: '#c2c9d6', description: 'Liquid-silver chrome luster' },
  { id: 'quartz', label: 'Quartz', swatch: '#e0e6f0', description: 'Frosted crystalline glass' },
  { id: 'bronze', label: 'Bronze', swatch: '#947a63', description: 'Brushed warm titanium' },
] as const;

export const COMPANION_EXPRESSIVITY_LEVELS: readonly CompanionExpressivityOption[] = [
  { id: 'quiet', label: 'Quiet', description: 'Restrained motion with minimal reactions' },
  { id: 'balanced', label: 'Balanced', description: 'Natural studio rhythm and micro-reactions' },
  { id: 'playful', label: 'Playful', description: 'Livelier emotes and expressive motion' },
] as const;

export const COMPANION_IDLE_STYLES: readonly CompanionIdleStyleOption[] = [
  { id: 'eyes', label: 'Eyes', description: 'Luminous studio cabochon eyes at rest' },
  { id: 'horizon', label: 'Horizon', description: 'Serene glowing equatorial horizon ribbon' },
  { id: 'eclipse', label: 'Eclipse', description: 'Sculptural obsidian lunar ring and corona' },
] as const;

export const COMPANION_PRESETS: readonly CompanionPreset[] = [
  {
    id: 'obsidianCalm',
    label: 'Obsidian Calm',
    description: 'Horizon · Quiet',
    vessel: 'obsidian',
    idleStyle: 'horizon',
    expressivity: 'quiet',
    swatch: '#2e3038',
  },
  {
    id: 'mercuryPlayful',
    label: 'Mercury Playful',
    description: 'Eyes · Playful',
    vessel: 'mercury',
    idleStyle: 'eyes',
    expressivity: 'playful',
    swatch: '#c2c9d6',
  },
  {
    id: 'quartzMinimal',
    label: 'Quartz Minimal',
    description: 'Eclipse · Quiet',
    vessel: 'quartz',
    idleStyle: 'eclipse',
    expressivity: 'quiet',
    swatch: '#e0e6f0',
  },
  {
    id: 'bronzeStudio',
    label: 'Bronze Studio',
    description: 'Eyes · Balanced',
    vessel: 'bronze',
    idleStyle: 'eyes',
    expressivity: 'balanced',
    swatch: '#947a63',
  },
] as const;

const KEY = 'superspace.theme';
const BG_KEY = 'superspace.bg';
const EYE_COLOR_KEY = 'superspace.eyeColor';
const VESSEL_FINISH_KEY = 'superspace.vesselFinish';
const EXPRESSIVITY_KEY = 'superspace.expressivity';
const IDLE_STYLE_KEY = 'superspace.idleStyle';

export const themeStore = new Store<ThemePreference>('system');
export const backgroundStore = new Store<BackgroundStyle>('quiet');
export const eyeColorStore = new Store<CompanionEyeColor>('glacier');
export const vesselFinishStore = new Store<CompanionVesselFinish>('obsidian');
export const expressivityStore = new Store<CompanionExpressivity>('balanced');
export const orbIdleStyleStore = new Store<OrbIdleStyle>('eyes');

function isValidEyeColor(raw: string | null | undefined): raw is CompanionEyeColor {
  return COMPANION_EYE_COLORS.some((c) => c.id === raw);
}

export function isValidVesselFinish(raw: string | null | undefined): raw is CompanionVesselFinish {
  return COMPANION_VESSEL_FINISHES.some((f) => f.id === raw);
}

export function isValidExpressivity(raw: string | null | undefined): raw is CompanionExpressivity {
  return COMPANION_EXPRESSIVITY_LEVELS.some((e) => e.id === raw);
}

export function isValidOrbIdleStyle(raw: string | null | undefined): raw is OrbIdleStyle {
  return COMPANION_IDLE_STYLES.some((s) => s.id === raw);
}

export function isValidCompanionPreset(raw: string | null | undefined): raw is CompanionPresetId {
  return COMPANION_PRESETS.some((p) => p.id === raw);
}

function readStoredEyeColor(): CompanionEyeColor {
  try {
    const raw = localStorage.getItem(EYE_COLOR_KEY);
    if (isValidEyeColor(raw)) return raw;
  } catch {
    // Private mode or non-browser test env: default to glacier.
  }
  return 'glacier';
}

export function readStoredVesselFinish(): CompanionVesselFinish {
  try {
    const raw = localStorage.getItem(VESSEL_FINISH_KEY);
    if (isValidVesselFinish(raw)) return raw;
  } catch {
    // Private mode or non-browser test env: default to obsidian.
  }
  return 'obsidian';
}

export function readStoredExpressivity(): CompanionExpressivity {
  try {
    const raw = localStorage.getItem(EXPRESSIVITY_KEY);
    if (isValidExpressivity(raw)) return raw;
  } catch {
    // Private mode or non-browser test env: default to balanced.
  }
  return 'balanced';
}

export function readStoredOrbIdleStyle(): OrbIdleStyle {
  try {
    const raw = localStorage.getItem(IDLE_STYLE_KEY);
    if (isValidOrbIdleStyle(raw)) return raw;
  } catch {
    // Private mode or non-browser test env: default to eyes.
  }
  return 'eyes';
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
    if (raw === 'depth' || raw === 'quiet' || raw === 'solid') return raw;
  } catch {
    // Private mode: default to quiet.
  }
  return 'quiet';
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

function applyVesselFinishToDocument(finish: CompanionVesselFinish): void {
  if (typeof document === 'undefined') return;
  const root = document.documentElement;
  if (finish === 'obsidian') delete root.dataset.vesselFinish;
  else root.dataset.vesselFinish = finish;
}

/** Updates and persists the Companion eye color preference for this browser. */
export function setCompanionEyeColor(color: CompanionEyeColor): void {
  const safe: CompanionEyeColor = isValidEyeColor(color) ? color : 'glacier';
  try {
    if (safe === 'glacier') localStorage.removeItem(EYE_COLOR_KEY);
    else localStorage.setItem(EYE_COLOR_KEY, safe);
  } catch {
    // Private mode or non-browser test env: the choice lasts for this page only.
  }
  eyeColorStore.set(safe);
}

/** Updates and persists the Companion Orb vessel finish preference for this browser. */
export function setCompanionVesselFinish(finish: CompanionVesselFinish): void {
  const safe: CompanionVesselFinish = isValidVesselFinish(finish) ? finish : 'obsidian';
  try {
    if (safe === 'obsidian') localStorage.removeItem(VESSEL_FINISH_KEY);
    else localStorage.setItem(VESSEL_FINISH_KEY, safe);
  } catch {
    // Private mode or non-browser test env: the choice lasts for this page only.
  }
  vesselFinishStore.set(safe);
  applyVesselFinishToDocument(safe);
}

/** Updates and persists the Companion Orb expressivity preference for this browser. */
export function setCompanionExpressivity(level: CompanionExpressivity): void {
  const safe: CompanionExpressivity = isValidExpressivity(level) ? level : 'balanced';
  try {
    if (safe === 'balanced') localStorage.removeItem(EXPRESSIVITY_KEY);
    else localStorage.setItem(EXPRESSIVITY_KEY, safe);
  } catch {
    // Private mode or non-browser test env: the choice lasts for this page only.
  }
  expressivityStore.set(safe);
}

/** Updates and persists the Companion Orb idle style preference for this browser. */
export function setOrbIdleStyle(style: OrbIdleStyle): void {
  const safe: OrbIdleStyle = isValidOrbIdleStyle(style) ? style : 'eyes';
  try {
    if (safe === 'eyes') localStorage.removeItem(IDLE_STYLE_KEY);
    else localStorage.setItem(IDLE_STYLE_KEY, safe);
  } catch {
    // Private mode or non-browser test env: the choice lasts for this page only.
  }
  orbIdleStyleStore.set(safe);
}

/** Applies a curated Companion Orb preset (vessel finish, idle style, expressivity) and persists it. */
export function applyCompanionPreset(id: CompanionPresetId): CompanionPreset | undefined {
  const preset = COMPANION_PRESETS.find((p) => p.id === id);
  if (!preset) return undefined;
  setCompanionVesselFinish(preset.vessel);
  setOrbIdleStyle(preset.idleStyle);
  setCompanionExpressivity(preset.expressivity);
  return preset;
}

/** Returns the curated Companion preset matching the given vessel, idle style, and expressivity, or undefined if customized. */
export function matchingCompanionPreset(
  vessel: CompanionVesselFinish,
  idleStyle: OrbIdleStyle,
  expressivity: CompanionExpressivity,
): CompanionPreset | undefined {
  return COMPANION_PRESETS.find(
    (p) => p.vessel === vessel && p.idleStyle === idleStyle && p.expressivity === expressivity,
  );
}

/** Initializes theme, background style, and Companion preferences from URL overrides or localStorage on app boot. */
export function applyTheme(): void {
  const params = typeof location !== 'undefined' ? new URLSearchParams(location.search) : new URLSearchParams();
  const askedEyeColor = params.get('eyeColor');
  if (isValidEyeColor(askedEyeColor)) {
    setCompanionEyeColor(askedEyeColor);
  } else {
    eyeColorStore.set(readStoredEyeColor());
  }

  const askedPreset = params.get('preset');
  const appliedPreset = isValidCompanionPreset(askedPreset)
    ? applyCompanionPreset(askedPreset)
    : undefined;

  const askedVesselFinish = params.get('vesselFinish');
  if (isValidVesselFinish(askedVesselFinish)) {
    setCompanionVesselFinish(askedVesselFinish);
  } else if (!appliedPreset) {
    const storedFinish = readStoredVesselFinish();
    vesselFinishStore.set(storedFinish);
    applyVesselFinishToDocument(storedFinish);
  }

  const askedExpressivity = params.get('expressivity');
  if (isValidExpressivity(askedExpressivity)) {
    setCompanionExpressivity(askedExpressivity);
  } else if (!appliedPreset) {
    expressivityStore.set(readStoredExpressivity());
  }

  const askedIdleStyle = params.get('idleStyle');
  if (isValidOrbIdleStyle(askedIdleStyle)) {
    setOrbIdleStyle(askedIdleStyle);
  } else if (!appliedPreset) {
    orbIdleStyleStore.set(readStoredOrbIdleStyle());
  }

  const askedBg = params.get('bg');
  if (askedBg === 'depth' || askedBg === 'quiet' || askedBg === 'solid') {
    setBackgroundStyle(askedBg);
  } else if (askedBg === 'contours') {
    setBackgroundStyle('quiet');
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
  if (typeof document !== 'undefined') applyToDocument(stored);
}
