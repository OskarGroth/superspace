// The sidebar's project groups: one per repository or folder (its full path), named by the
// folder, with as much of the path before it as it takes to tell same-named ones apart.

import type { SessionSummary } from '../../shared/types.ts';

export interface Group {
  key: string;
  name: string;
  path: string;
  sessions: SessionSummary[];
}

export function groupSessions(sessions: SessionSummary[], filter: string): Group[] {
  const groups = new Map<string, Group>();
  for (const s of sessions) {
    let g = groups.get(s.project.key);
    if (!g) groups.set(s.project.key, (g = { key: s.project.key, name: s.project.name, path: s.project.path, sessions: [] }));
    g.sessions.push(s);
  }
  // Names from the whole list, so they don't change as the filter hides a namesake; the
  // filter then matches a group's full name ("acme-app · demo") or a session's title.
  const named = disambiguate([...groups.values()]);
  const q = filter.trim().toLowerCase();
  if (!q) return named; // Sessions arrive newest first, so groups are ordered by their newest session.
  return named
    .map((g) => (g.name.toLowerCase().includes(q) ? g : { ...g, sessions: g.sessions.filter((s) => s.title.toLowerCase().includes(q)) }))
    .filter((g) => g.sessions.length > 0);
}

/** "acme-app" twice becomes "acme-app · demo" and "acme-app · workspace" (more of the path if needed). */
function disambiguate(groups: Group[]): Group[] {
  // A project known only by its transcript folder's name has no path to tell it apart by.
  const parts = (g: Group) => (g.path ? g.path.split('/').filter(Boolean) : [g.name]);
  for (let depth = 1; depth < 8; depth++) {
    const byName = new Map<string, Group[]>();
    for (const g of groups) byName.set(g.name, [...(byName.get(g.name) ?? []), g]);
    const clashes = [...byName.values()].filter((list) => list.length > 1);
    if (!clashes.length) break;
    for (const list of clashes)
      for (const g of list) {
        const p = parts(g);
        const parents = p.slice(Math.max(0, p.length - 1 - depth), p.length - 1);
        if (parents.length) g.name = `${p.at(-1)} · ${parents.join('/')}`;
      }
  }
  return groups;
}
