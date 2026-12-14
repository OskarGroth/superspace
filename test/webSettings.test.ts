// Unit & hygiene tests for Wave-3 Milestone 10:
// - Pure-TS 2-tier Settings cross-category search (`web/src/state/settingsSearch.ts`)
// - Companion Orb vessel finish & expressivity stores (`web/src/theme.ts`)
// - Static CSS / TSX anti-slop, Light Opal, mobile iPhone, reduced-motion, and Solid 2 guardrails

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  availableSettingsItems,
  filterSettings,
  groupSettingsByCategory,
  SETTINGS_CATEGORIES,
  SETTINGS_ITEMS,
  tokenizeSettingsQuery,
} from '../web/src/state/settingsSearch.ts';
import {
  applyTheme,
  COMPANION_EXPRESSIVITY_LEVELS,
  COMPANION_VESSEL_FINISHES,
  expressivityStore,
  isValidExpressivity,
  isValidVesselFinish,
  readStoredExpressivity,
  readStoredVesselFinish,
  setCompanionExpressivity,
  setCompanionVesselFinish,
  vesselFinishStore,
  type CompanionExpressivity,
  type CompanionVesselFinish,
} from '../web/src/theme.ts';

function stubMemoryStorage() {
  const map = new Map<string, string>();
  vi.stubGlobal('localStorage', {
    getItem: (key: string) => map.get(key) ?? null,
    setItem: (key: string, val: string) => {
      map.set(key, val);
    },
    removeItem: (key: string) => {
      map.delete(key);
    },
    clear: () => {
      map.clear();
    },
  });
  return map;
}

afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  vesselFinishStore.set('obsidian');
  expressivityStore.set('balanced');
});

describe('settingsSearch.ts — 2-tier cross-category search & descriptors', () => {
  it('defines the 6 sentence-case categories with zero ALL-CAPS titles', () => {
    expect(SETTINGS_CATEGORIES.map((c) => c.label)).toEqual([
      'General',
      'Appearance',
      'Companion',
      'Voice & Alerts',
      'Workspaces',
      'Remote & Pairing',
    ]);
    for (const cat of SETTINGS_CATEGORIES) {
      expect(cat.label).not.toBe(cat.label.toUpperCase());
    }
  });

  it('resets cleanly on empty or whitespace query and gates desktopOnly items', () => {
    const webAll = filterSettings('   ', { hasAppIconPicker: false });
    expect(webAll.isSearching).toBe(false);
    expect(webAll.query).toBe('');
    expect(webAll.matchingIds.has('app-icon')).toBe(false);
    expect(webAll.totalMatches).toBe(availableSettingsItems({ hasAppIconPicker: false }).length);
    expect(webAll.countsByCategory.general).toBe(2);
    expect(webAll.countsByCategory.companion).toBe(3);

    const desktopAll = filterSettings('', { hasAppIconPicker: true });
    expect(desktopAll.matchingIds.has('app-icon')).toBe(true);
    expect(desktopAll.countsByCategory.general).toBe(3);
    expect(desktopAll.totalMatches).toBe(SETTINGS_ITEMS.length);
  });

  it('filters across categories by title, consequence description, and keywords with accurate category counts', () => {
    // "obsidian" spans Appearance (theme) and Companion (vessel finish)
    const obsidian = filterSettings('obsidian');
    expect(obsidian.isSearching).toBe(true);
    expect(obsidian.matchingIds.has('theme')).toBe(true);
    expect(obsidian.matchingIds.has('companion-vessel-finish')).toBe(true);
    expect(obsidian.countsByCategory.appearance).toBe(1);
    expect(obsidian.countsByCategory.companion).toBe(1);
    expect(obsidian.matchingCategories).toEqual(['appearance', 'companion']);

    // Vessel material keywords
    for (const finish of ['mercury', 'quartz', 'bronze']) {
      const res = filterSettings(finish);
      expect(res.matchingIds.has('companion-vessel-finish'), `keyword=${finish}`).toBe(true);
      expect(res.countsByCategory.companion).toBeGreaterThanOrEqual(1);
    }

    // Pairing, voice, worktrees, permissions
    expect(filterSettings('qr').matchingIds.has('pair-device')).toBe(true);
    expect(filterSettings('whisper').matchingIds.has('voice-transcription')).toBe(true);
    expect(filterSettings('worktree').matchingIds.has('worktrees')).toBe(true);
    expect(filterSettings('super').matchingIds.has('default-permission-mode')).toBe(true);
  });

  it('requires every whitespace-delimited token to match (AND semantics) and handles zero-match queries', () => {
    expect(tokenizeSettingsQuery('  Companion   Bronze  ')).toEqual(['companion', 'bronze']);

    const narrowed = filterSettings('companion bronze');
    expect(narrowed.matchingItems.map((i) => i.id)).toEqual(['companion-vessel-finish']);
    expect(narrowed.totalMatches).toBe(1);

    const pushIphone = filterSettings('push iphone');
    expect(pushIphone.matchingItems.map((i) => i.id)).toEqual(['push-notifications']);

    const none = filterSettings('zzzz-no-such-setting');
    expect(none.isSearching).toBe(true);
    expect(none.totalMatches).toBe(0);
    expect(none.matchingCategories).toEqual([]);
    expect(Object.values(none.countsByCategory).every((n) => n === 0)).toBe(true);
  });

  it('groups matching descriptors in canonical category order', () => {
    const reversed = [...availableSettingsItems({ hasAppIconPicker: false })].reverse();
    const grouped = groupSettingsByCategory(reversed);
    expect(grouped.map((g) => g.category.id)).toEqual([
      'general',
      'appearance',
      'companion',
      'voice',
      'workspaces',
      'remote',
    ]);
  });
});

describe('vesselFinishStore & expressivityStore — persistence & safe fallbacks', () => {
  it('exports all 4 macOS-parity vessel finishes and 3 expressivity levels with metadata', () => {
    expect(COMPANION_VESSEL_FINISHES.map((f) => f.id)).toEqual([
      'obsidian',
      'mercury',
      'quartz',
      'bronze',
    ]);
    for (const f of COMPANION_VESSEL_FINISHES) {
      expect(f.label.length).toBeGreaterThan(0);
      expect(f.swatch).toMatch(/^#[0-9a-f]{6}$/i);
      expect(f.description.length).toBeGreaterThan(0);
    }

    expect(COMPANION_EXPRESSIVITY_LEVELS.map((e) => e.id)).toEqual([
      'quiet',
      'balanced',
      'playful',
    ]);
    for (const e of COMPANION_EXPRESSIVITY_LEVELS) {
      expect(e.label.length).toBeGreaterThan(0);
      expect(e.description.length).toBeGreaterThan(0);
    }
  });

  it('persists vesselFinish & expressivity to localStorage and removes keys on default reset', () => {
    const storage = stubMemoryStorage();

    setCompanionVesselFinish('mercury');
    expect(vesselFinishStore.get()).toBe('mercury');
    expect(storage.get('superspace.vesselFinish')).toBe('mercury');
    expect(readStoredVesselFinish()).toBe('mercury');

    setCompanionVesselFinish('bronze');
    expect(vesselFinishStore.get()).toBe('bronze');
    expect(storage.get('superspace.vesselFinish')).toBe('bronze');

    setCompanionVesselFinish('obsidian');
    expect(vesselFinishStore.get()).toBe('obsidian');
    expect(storage.has('superspace.vesselFinish')).toBe(false);
    expect(readStoredVesselFinish()).toBe('obsidian');

    setCompanionExpressivity('playful');
    expect(expressivityStore.get()).toBe('playful');
    expect(storage.get('superspace.expressivity')).toBe('playful');
    expect(readStoredExpressivity()).toBe('playful');

    setCompanionExpressivity('quiet');
    expect(expressivityStore.get()).toBe('quiet');
    expect(storage.get('superspace.expressivity')).toBe('quiet');

    setCompanionExpressivity('balanced');
    expect(expressivityStore.get()).toBe('balanced');
    expect(storage.has('superspace.expressivity')).toBe(false);
    expect(readStoredExpressivity()).toBe('balanced');
  });

  it('falls back safely on invalid stored values, invalid setter inputs, and throwing Safari private storage', () => {
    const storage = stubMemoryStorage();
    storage.set('superspace.vesselFinish', 'neon-chrome');
    storage.set('superspace.expressivity', 'chaotic');

    expect(isValidVesselFinish('neon-chrome')).toBe(false);
    expect(isValidExpressivity('chaotic')).toBe(false);
    expect(readStoredVesselFinish()).toBe('obsidian');
    expect(readStoredExpressivity()).toBe('balanced');

    // Invalid runtime values passed to setters normalize cleanly
    setCompanionVesselFinish('invalid' as CompanionVesselFinish);
    expect(vesselFinishStore.get()).toBe('obsidian');
    setCompanionExpressivity('invalid' as CompanionExpressivity);
    expect(expressivityStore.get()).toBe('balanced');

    // Throwing storage (Safari private mode / blocked cookies) never throws
    vi.stubGlobal('localStorage', {
      getItem: () => {
        throw new Error('SecurityError');
      },
      setItem: () => {
        throw new Error('QuotaExceededError');
      },
      removeItem: () => {
        throw new Error('SecurityError');
      },
    });
    expect(readStoredVesselFinish()).toBe('obsidian');
    expect(readStoredExpressivity()).toBe('balanced');
    expect(() => setCompanionVesselFinish('quartz')).not.toThrow();
    expect(vesselFinishStore.get()).toBe('quartz');
    expect(() => setCompanionExpressivity('quiet')).not.toThrow();
    expect(expressivityStore.get()).toBe('quiet');
  });

  it('hydrates stored preferences and URL overrides via applyTheme()', () => {
    const storage = stubMemoryStorage();
    storage.set('superspace.vesselFinish', 'quartz');
    storage.set('superspace.expressivity', 'quiet');
    vi.stubGlobal('location', { search: '' });

    applyTheme();
    expect(vesselFinishStore.get()).toBe('quartz');
    expect(expressivityStore.get()).toBe('quiet');

    vi.stubGlobal('location', { search: '?vesselFinish=bronze&expressivity=playful' });
    applyTheme();
    expect(vesselFinishStore.get()).toBe('bronze');
    expect(expressivityStore.get()).toBe('playful');
    expect(storage.get('superspace.vesselFinish')).toBe('bronze');
    expect(storage.get('superspace.expressivity')).toBe('playful');
  });
});

describe('SettingsModal, settingsModal.css & LivingOrb static hygiene guardrails', () => {
  const settingsCssPath = fileURLToPath(
    new URL('../web/src/construct/settingsModal.css', import.meta.url),
  );
  const settingsTsxPath = fileURLToPath(
    new URL('../web/src/construct/SettingsModal.tsx', import.meta.url),
  );
  const livingOrbTsxPath = fileURLToPath(new URL('../web/src/LivingOrb.tsx', import.meta.url));
  const constructCssPath = fileURLToPath(
    new URL('../web/src/styles/construct.css', import.meta.url),
  );

  const rawSettingsCss = readFileSync(settingsCssPath, 'utf8');
  const settingsCss = rawSettingsCss.replace(/\/\*[\s\S]*?\*\//g, '');
  const settingsTsx = readFileSync(settingsTsxPath, 'utf8');
  const livingOrbTsx = readFileSync(livingOrbTsxPath, 'utf8');
  const constructCss = readFileSync(constructCssPath, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');

  it('enforces zero ALL-CAPS, zero backdrop-filter: var(...), full Light Opal + reduced-motion + iPhone mobile invariants, and balanced CSS braces', () => {
    expect(settingsCss).not.toMatch(/text-transform\s*:\s*uppercase/i);
    // Also verify `.settings-section-title` in construct.css no longer forces ALL-CAPS
    const sectionTitleBlock = constructCss.match(/\.settings-section-title\s*\{[^}]*\}/);
    expect(sectionTitleBlock?.[0] ?? '').not.toMatch(/text-transform\s*:\s*uppercase/i);

    expect(settingsCss).not.toMatch(/backdrop-filter\s*:\s*var\(/i);
    expect(settingsCss).toMatch(/-webkit-backdrop-filter\s*:\s*blur\(/i);
    expect(settingsCss).toMatch(/backdrop-filter\s*:\s*blur\(/i);

    // Light Opal parity across both explicit theme attribute and system media query
    expect(settingsCss).toContain(":root[data-theme='light']");
    expect(settingsCss).toContain('@media (prefers-color-scheme: light)');
    expect(settingsCss).toContain('@media (prefers-reduced-motion: reduce)');

    // iPhone / mobile responsive touch targets & safe areas
    expect(settingsCss).toContain('100dvh');
    expect(settingsCss).toContain('env(safe-area-inset-top)');
    expect(settingsCss).toContain('env(safe-area-inset-bottom)');
    expect(settingsCss).toContain('min-height: 44px');

    // Balanced CSS braces (no accidentally nested top-level rule)
    let depth = 0;
    let atRule = 0;
    for (const line of settingsCss.split('\n')) {
      if (/^[^\s@}]/.test(line) && line.includes('{')) {
        expect(depth - atRule, line).toBe(0);
      }
      for (const ch of line) {
        if (ch === '{') {
          if (depth === 0 && line.trimStart().startsWith('@')) atRule = 1;
          depth++;
        } else if (ch === '}') {
          depth--;
          if (depth === 0) atRule = 0;
        }
      }
      expect(depth).toBeGreaterThanOrEqual(0);
    }
    expect(depth).toBe(0);
  });

  it('enforces zero decorative <kbd> badges, zero Solid 1 anti-patterns, and preserves all Settings & Companion Orb capabilities', () => {
    const stripComments = (src: string) =>
      src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/\/\/.*$/gm, '');
    const cleanSettingsTsx = stripComments(settingsTsx);
    const cleanOrbTsx = stripComments(livingOrbTsx);

    // Zero <kbd> badges in SettingsModal
    expect(cleanSettingsTsx).not.toContain('<kbd');

    // Zero Solid 1 anti-patterns across SettingsModal & LivingOrb
    for (const [label, src] of [
      ['SettingsModal.tsx', cleanSettingsTsx],
      ['LivingOrb.tsx', cleanOrbTsx],
    ] as const) {
      expect(src, label).not.toMatch(/\b(onMount|onCleanup|createResource|mergeProps|splitProps)\b/);
      expect(src, label).not.toContain('classList=');
      expect(src, label).not.toContain("'solid-js/web'");
      expect(src, label).not.toContain("'solid-js/store'");
      expect(src, label).not.toMatch(/function\s+\w+\s*\(\s*\{/);
    }

    // Preserved core Settings features & new Companion Orb controls
    expect(cleanSettingsTsx).toContain('<LivingOrb');
    expect(cleanSettingsTsx).toContain('COMPANION_VESSEL_FINISHES');
    expect(cleanSettingsTsx).toContain('COMPANION_EXPRESSIVITY_LEVELS');
    expect(cleanSettingsTsx).toContain('role="switch"');
    expect(cleanSettingsTsx).toContain('<AccountsSection');
    expect(cleanSettingsTsx).toContain('<WorktreesSection');
    expect(cleanSettingsTsx).toContain('cancelPairing');
    expect(cleanSettingsTsx).toContain('Default Permission Mode');
    expect(cleanSettingsTsx.match(/id="settings-default-mode-label"/g)?.length).toBe(1);
    expect(cleanSettingsTsx).toContain('⌘⇧M');

    // LivingOrb subscribes to vessel finish & expressivity and respects reduced motion
    expect(cleanOrbTsx).toContain('vesselFinishStore');
    expect(cleanOrbTsx).toContain('expressivityStore');
    expect(cleanOrbTsx).toContain('prefers-reduced-motion: reduce');
    for (const finish of ['obsidian', 'mercury', 'quartz', 'bronze']) {
      expect(cleanOrbTsx).toContain(finish);
    }
  });
});
