// The session list as pushed to open pages: only what changed since the last push.

import type { SessionSummary } from '../shared/types.ts';

/**
 * What changed between two lists: summaries added or changed, and ids gone. `timeOnly` when
 * every change is just a session's activity time or size (a busy transcript growing).
 */
export function listDelta(before: Map<string, string>, after: SessionSummary[]): { upsert: SessionSummary[]; remove: string[]; timeOnly: boolean; next: Map<string, string> } {
  const next = new Map(after.map((s) => [s.id, JSON.stringify(s)]));
  const upsert: SessionSummary[] = [];
  let timeOnly = true;
  for (const s of after) {
    const was = before.get(s.id);
    if (was === next.get(s.id)) continue;
    upsert.push(s);
    if (!was) timeOnly = false;
    else {
      const old = JSON.parse(was);
      if (JSON.stringify({ ...old, lastActivity: 0, size: 0, glance: undefined }) !== JSON.stringify({ ...s, lastActivity: 0, size: 0, glance: undefined })) timeOnly = false;
    }
  }
  const remove = [...before.keys()].filter((id) => !next.has(id));
  if (remove.length) timeOnly = false;
  return { upsert, remove, timeOnly, next };
}
