// Host-owned attention & live glance derivation.
//
// SECURITY INVARIANT (AGENTS.md):
// Untrusted content (agent messages, present_artifact calls, transcripts) MUST NEVER trigger
// approvals, mutate permission modes, or hijack attention / "needs you". `deriveAttention`
// inspects ONLY real host/runtime state (`live.pending`, host `agentNote`, runner `error`).

import type { AttentionKind, ChecklistItem, LiveState } from '../shared/types.ts';

const MAX_GLANCE_CHARS = 120;

/**
 * Derives a closed, typed `AttentionKind` strictly from real host/runtime signals.
 * Priority matches host status/waiting derivation:
 *   question > plan > approval > error (when not actively working) > hold (when not exited) > none.
 */
export function deriveAttention(live: LiveState | null | undefined, agentNote?: string): AttentionKind {
  if (live?.pending.some((p) => p.kind === 'question')) return 'question';
  if (live?.pending.some((p) => p.kind === 'plan')) return 'plan';
  if (live?.pending.some((p) => p.kind === 'permission')) return 'approval';
  if (live?.error && live.phase !== 'working') return 'error';
  if (agentNote && live?.phase !== 'exited') return 'hold';
  return 'none';
}

/** Strips markdown formatting, code fences, HTML tags, and control characters into a calm 1-line glance. */
function cleanGlance(raw: string): string {
  const text = raw
    // Remove closed fenced code blocks, then any trailing unclosed fence header/body.
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/```[\s\S]*$/g, ' ')
    // Unwrap markdown images/links before stripping inline markers.
    .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    // Strip HTML tags.
    .replace(/<[^>]*>/g, ' ')
    // Strip heading / quote / list prefixes at line starts.
    .replace(/^[ \t]*#{1,6}[ \t]+/gm, '')
    .replace(/^[ \t]*>[ \t]?/gm, '')
    .replace(/^[ \t]*(?:[-*+]|\d+\.)[ \t]+/gm, '')
    // Strip inline code ticks and emphasis/strikethrough delimiters.
    .replace(/[`*_~]+/g, '')
    // Strip ASCII control characters (including newlines, tabs, NUL, DEL).
    .replace(/[\u0000-\u001f\u007f]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();

  if (!text) return '';
  if (text.length <= MAX_GLANCE_CHARS) return text;
  return `${text.slice(0, MAX_GLANCE_CHARS - 1).trimEnd()}…`;
}

/**
 * Derives a calm single-line live glance (<=120 chars) while a session is actively working
 * and not blocked on a pending request.
 *
 * Priority: active `doing` checklist item > cleaned streaming partial text > `'Thinking…'`.
 */
export function deriveGlance(live: LiveState | null | undefined, checklist?: ChecklistItem[]): string | undefined {
  if (!live || live.phase !== 'working' || live.pending.length > 0) return undefined;

  const doing = checklist?.find((item) => item.state === 'doing');
  if (doing) {
    const cleaned = cleanGlance(doing.text);
    if (cleaned) return cleaned;
  }

  if (live.partial?.text) {
    const cleaned = cleanGlance(live.partial.text);
    if (cleaned) return cleaned;
  }

  if (live.partial?.thinking) return 'Thinking…';
  return undefined;
}
