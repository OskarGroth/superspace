// Pure TypeScript descriptors & cross-category instant search for 2-tier Settings.
// Zero Solid or DOM dependencies so filtering logic stays deterministic and directly unit-testable.

export type SettingsCategoryId =
  | 'general'
  | 'appearance'
  | 'companion'
  | 'voice'
  | 'workspaces'
  | 'remote';

export type SettingsItemId =
  | 'default-permission-mode'
  | 'app-icon'
  | 'shortcuts'
  | 'theme'
  | 'background'
  | 'companion-presets'
  | 'companion-idle-style'
  | 'companion-eye-color'
  | 'companion-vessel-finish'
  | 'companion-expressivity'
  | 'voice-transcription'
  | 'push-notifications'
  | 'claude-accounts'
  | 'worktrees'
  | 'host-connection'
  | 'pair-device';

export interface SettingsCategoryMeta {
  id: SettingsCategoryId;
  label: string;
  description: string;
}

export interface SettingsItemDescriptor {
  id: SettingsItemId;
  category: SettingsCategoryId;
  group: string;
  title: string;
  subtitle: string;
  keywords: readonly string[];
  /** Shown only when running inside the macOS desktop bridge with app-icon switching. */
  desktopOnly?: boolean;
}

export interface SettingsFilterOptions {
  hasAppIconPicker?: boolean;
}

export interface SettingsSearchResult {
  query: string;
  isSearching: boolean;
  matchingItems: SettingsItemDescriptor[];
  matchingIds: ReadonlySet<SettingsItemId>;
  countsByCategory: Record<SettingsCategoryId, number>;
  matchingCategories: SettingsCategoryId[];
  totalMatches: number;
}

export interface SettingsCategoryGroup {
  category: SettingsCategoryMeta;
  items: SettingsItemDescriptor[];
}

export const SETTINGS_CATEGORIES: readonly SettingsCategoryMeta[] = [
  {
    id: 'general',
    label: 'General',
    description: 'Default permissions, desktop app icon, and keyboard navigation',
  },
  {
    id: 'appearance',
    label: 'Appearance',
    description: 'Dark Obsidian and Light Opal theme and living canvas backdrop',
  },
  {
    id: 'companion',
    label: 'Companion',
    description: 'Curated presets, idle style, eye tint, vessel finish, and expressivity',
  },
  {
    id: 'voice',
    label: 'Voice & Alerts',
    description: 'Local Metal Whisper dictation and zero-content push notifications',
  },
  {
    id: 'workspaces',
    label: 'Workspaces',
    description: 'Claude CLI accounts, headroom, and isolated git worktrees',
  },
  {
    id: 'remote',
    label: 'Remote & Pairing',
    description: 'Host connection status and single-use QR device pairing',
  },
] as const;

export const SETTINGS_ITEMS: readonly SettingsItemDescriptor[] = [
  // General
  {
    id: 'default-permission-mode',
    category: 'general',
    group: 'Permissions',
    title: 'Default Permission Mode',
    subtitle: 'Applies to new threads and syncs across your devices',
    keywords: ['permission', 'approval', 'super', 'auto', 'ask', 'plan', 'mode', 'safety', 'default'],
  },
  {
    id: 'app-icon',
    category: 'general',
    group: 'Desktop app',
    title: 'App icon',
    subtitle: 'Choose the dock icon finish saved on this Mac',
    keywords: ['app', 'icon', 'dock', 'mac', 'desktop', 'obsidian', 'porcelain', 'system'],
    desktopOnly: true,
  },
  {
    id: 'shortcuts',
    category: 'general',
    group: 'Keyboard',
    title: 'Keyboard shortcuts',
    subtitle: 'Quick navigation, command palette, and permission mode cycling',
    keywords: ['shortcuts', 'keyboard', 'hotkeys', 'command', 'sidebar', 'changes', 'cycle', 'search'],
  },

  // Appearance
  {
    id: 'theme',
    category: 'appearance',
    group: 'Surface',
    title: 'Theme',
    subtitle: 'Switches between Dark Obsidian, Light Opal, or system appearance',
    keywords: ['theme', 'dark', 'light', 'system', 'obsidian', 'opal', 'daylight', 'appearance'],
  },
  {
    id: 'background',
    category: 'appearance',
    group: 'Living backdrop',
    title: 'Backdrop style',
    subtitle: 'Ambient shader atmosphere rendered behind the open workspace canvas',
    keywords: ['backdrop', 'background', 'contours', 'depth', 'quiet', 'solid', 'canvas', 'shader', 'aurora'],
  },

  // Companion
  {
    id: 'companion-presets',
    category: 'companion',
    group: 'Living Glass Orb',
    title: 'Presets',
    subtitle: 'Curated vessel, idle style, and expressivity combinations',
    keywords: [
      'companion',
      'orb',
      'preset',
      'presets',
      'obsidian',
      'calm',
      'mercury',
      'playful',
      'quartz',
      'minimal',
      'bronze',
      'studio',
      'curated',
    ],
  },
  {
    id: 'companion-idle-style',
    category: 'companion',
    group: 'Living Glass Orb',
    title: 'Idle style',
    subtitle: 'Resting optical projection shown while agents are calm',
    keywords: [
      'companion',
      'orb',
      'idle',
      'style',
      'eyes',
      'horizon',
      'eclipse',
      'lunar',
      'corona',
      'resting',
      'calm',
      'ribbon',
    ],
  },
  {
    id: 'companion-eye-color',
    category: 'companion',
    group: 'Living Glass Orb',
    title: 'Eye color',
    subtitle: 'Cabochon lens tint for the companion orb; never alters semantic amber alerts',
    keywords: ['companion', 'orb', 'eyes', 'color', 'glacier', 'emerald', 'violet', 'rose', 'amber', 'cobalt', 'frost'],
  },
  {
    id: 'companion-vessel-finish',
    category: 'companion',
    group: 'Living Glass Orb',
    title: 'Vessel finish',
    subtitle: 'Optical sphere material finish across dark obsidian and light opal',
    keywords: ['companion', 'orb', 'vessel', 'finish', 'material', 'obsidian', 'mercury', 'quartz', 'bronze', 'glass', 'chrome'],
  },
  {
    id: 'companion-expressivity',
    category: 'companion',
    group: 'Living Glass Orb',
    title: 'Expressivity',
    subtitle: 'Controls how restrained or lively companion reactions feel',
    keywords: ['companion', 'orb', 'expressivity', 'quiet', 'balanced', 'playful', 'emotes', 'reactions', 'motion'],
  },

  // Voice & Alerts
  {
    id: 'voice-transcription',
    category: 'voice',
    group: 'Voice',
    title: 'Local voice transcription',
    subtitle: 'On-device Metal Whisper dictation with zero cloud audio',
    keywords: ['voice', 'dictation', 'whisper', 'transcription', 'microphone', 'speech', 'metal', 'local'],
  },
  {
    id: 'push-notifications',
    category: 'voice',
    group: 'Alerts',
    title: 'Push notifications',
    subtitle: 'Zero-content alerts when an agent needs your input',
    keywords: ['push', 'notifications', 'alerts', 'iphone', 'safari', 'home screen', 'ping', 'test'],
  },

  // Workspaces
  {
    id: 'claude-accounts',
    category: 'workspaces',
    group: 'Accounts',
    title: 'Claude accounts',
    subtitle: 'Manage local CLI profiles and view remaining plan headroom',
    keywords: ['accounts', 'claude', 'profiles', 'login', 'quota', 'headroom', 'config'],
  },
  {
    id: 'worktrees',
    category: 'workspaces',
    group: 'Git worktrees',
    title: 'Isolated worktrees',
    subtitle: 'Inspect active branches and safely clean up finished worktrees',
    keywords: ['worktrees', 'git', 'branches', 'cleanup', 'isolated', 'disk', 'remove'],
  },

  // Remote & Pairing
  {
    id: 'host-connection',
    category: 'remote',
    group: 'Host',
    title: 'Host connection',
    subtitle: 'Live status of your local or Tailscale Superspace host',
    keywords: ['connection', 'host', 'device', 'local', 'tailscale', 'status', 'remote'],
  },
  {
    id: 'pair-device',
    category: 'remote',
    group: 'Device pairing',
    title: 'Pair a device',
    subtitle: 'Generate a single-use QR code and 6-digit ticket for iPhone or desktop',
    keywords: ['pair', 'pairing', 'qr', 'code', 'ticket', 'iphone', 'mobile', 'tailscale', 'link', 'remote'],
  },
] as const;

const CATEGORY_META_BY_ID: ReadonlyMap<SettingsCategoryId, SettingsCategoryMeta> = new Map(
  SETTINGS_CATEGORIES.map((c) => [c.id, c]),
);

function emptyCategoryCounts(): Record<SettingsCategoryId, number> {
  return {
    general: 0,
    appearance: 0,
    companion: 0,
    voice: 0,
    workspaces: 0,
    remote: 0,
  };
}

/** Normalizes user search text into lowercase whitespace-delimited tokens. */
export function tokenizeSettingsQuery(raw: string): string[] {
  return raw
    .trim()
    .toLowerCase()
    .split(/\s+/)
    .filter(Boolean);
}

/** Returns all settings descriptors available for the current runtime environment. */
export function availableSettingsItems(opts?: SettingsFilterOptions): SettingsItemDescriptor[] {
  const includeDesktop = Boolean(opts?.hasAppIconPicker);
  return SETTINGS_ITEMS.filter((item) => !item.desktopOnly || includeDesktop);
}

/** Filters settings across all categories by matching every query token against title, subtitle, group, category, and keywords. */
export function filterSettings(query: string, opts?: SettingsFilterOptions): SettingsSearchResult {
  const trimmed = query.trim();
  const tokens = tokenizeSettingsQuery(trimmed);
  const available = availableSettingsItems(opts);
  const isSearching = tokens.length > 0;

  const matchingItems = isSearching
    ? available.filter((item) => {
        const cat = CATEGORY_META_BY_ID.get(item.category);
        const haystack = [
          item.title,
          item.subtitle,
          item.group,
          cat?.label ?? '',
          ...item.keywords,
        ]
          .join(' ')
          .toLowerCase();
        return tokens.every((tok) => haystack.includes(tok));
      })
    : available;

  const countsByCategory = emptyCategoryCounts();
  for (const item of matchingItems) {
    countsByCategory[item.category]++;
  }

  const matchingCategories = SETTINGS_CATEGORIES.map((c) => c.id).filter(
    (id) => countsByCategory[id] > 0,
  );

  return {
    query: trimmed,
    isSearching,
    matchingItems,
    matchingIds: new Set(matchingItems.map((i) => i.id)),
    countsByCategory,
    matchingCategories,
    totalMatches: matchingItems.length,
  };
}

/** Groups matching settings descriptors in canonical category order for search results display. */
export function groupSettingsByCategory(
  items: readonly SettingsItemDescriptor[],
): SettingsCategoryGroup[] {
  const byCategory = new Map<SettingsCategoryId, SettingsItemDescriptor[]>();
  for (const item of items) {
    const list = byCategory.get(item.category);
    if (list) list.push(item);
    else byCategory.set(item.category, [item]);
  }
  const groups: SettingsCategoryGroup[] = [];
  for (const cat of SETTINGS_CATEGORIES) {
    const list = byCategory.get(cat.id);
    if (list && list.length > 0) {
      groups.push({ category: cat, items: list });
    }
  }
  return groups;
}
