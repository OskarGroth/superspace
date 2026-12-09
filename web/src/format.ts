import type { BackendId, SessionStatus } from '../../shared/types.ts';

export function backendLabel(backend: BackendId | undefined): string {
  if (backend === 'codex') return 'Codex';
  if (backend === 'antigravity') return 'Antigravity';
  return 'Claude';
}

export function ago(ms: number, now = Date.now()): string {
  const s = Math.max(0, Math.round((now - ms) / 1000));
  if (s < 60) return 'now';
  const m = Math.round(s / 60);
  if (m < 60) return `${m}m`;
  const h = Math.round(m / 60);
  if (h < 48) return `${h}h`;
  const d = Math.round(h / 24);
  if (d < 60) return `${d}d`;
  return new Date(ms).toLocaleDateString();
}

export function bytes(n: number): string {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(0)} KB`;
  return `${(n / 1024 / 1024).toFixed(1)} MB`;
}

export const STATUS_LABEL: Record<SessionStatus, string> = {
  working: 'Working',
  waiting: 'Waiting for you',
  idle: 'Idle',
  'not-running': 'Not running',
};

/** A title without the emoji the Claude app puts in front, for a calmer list; kept if that's all there is. */
export function plainTitle(title: string): string {
  return title.replace(/^(?:\p{Extended_Pictographic}|\p{Regional_Indicator}|️|‍|\s)+/u, '') || title;
}

/** Claude Code's usual config folder, as a profile. */
export const MAIN_PROFILE = 'main';

/** A profile's name as shown: its folder name, and "Main" for the usual one. */
export function profileLabel(name: string | undefined): string {
  return !name || name === MAIN_PROFILE ? 'Main' : name;
}
