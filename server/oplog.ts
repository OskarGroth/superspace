// Operational events in the host's log: what happened to sessions, logins, devices and the
// host itself, so a problem can be traced afterwards. Never session content: only ids, exit
// codes, profile and device names, and short reasons Superspace or Claude Code's login check
// wrote. Each line is `event key=value …`.

type Value = string | number | boolean | null | undefined;

/** An error as the log may show it: its code or kind, never its message (which may quote what it read). */
export function errorCode(err: unknown): string {
  const e = err as { code?: unknown; name?: unknown } | undefined;
  return typeof e?.code === 'string' ? e.code : typeof e?.name === 'string' ? e.name : 'unknown';
}

/**
 * Like oplog, but the same event and key are written at most once a minute, with how many
 * were held back meanwhile: a device refused again and again doesn't push out the history.
 */
const lastSeen = new Map<string, { at: number; held: number }>();
export function oplogThrottled(event: string, key: string, fields: Record<string, Value>, every = 60_000): void {
  const k = `${event}\0${key}`;
  const seen = lastSeen.get(k);
  const now = Date.now();
  if (seen && now - seen.at < every) {
    seen.held++;
    return;
  }
  if (lastSeen.size > 1000) lastSeen.clear();
  lastSeen.set(k, { at: now, held: 0 });
  oplog(event, { ...fields, ...(seen?.held ? { repeats: seen.held } : {}) });
}

export function oplog(event: string, fields: Record<string, Value> = {}): void {
  const parts = Object.entries(fields)
    .filter(([, v]) => v !== undefined)
    .map(([k, v]) => `${k}=${typeof v === 'string' ? JSON.stringify(v.slice(0, 200)) : v}`);
  console.log([event, ...parts].join(' '));
}
