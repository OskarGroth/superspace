// Turn-linked agent-authored spoken briefs (pure presentation data; host-owned lifecycle).
//
// Authority split:
// - Agent supplies meaning via `submit_brief({ text })` (plain text, 25-60 words, no urgency/approval/playback control).
// - Host owns turn identity, replay deduplication, bounded replacement, SQLite durability (surviving host restarts),
//   FIFO queued prompt bindings, and authoritative turn-end eligibility.
// - Interrupted, errored, or exited turns discard uncommitted drafts across every cancellation entry point.
// - Client owns playback permission, single-device targeting, barge-in, and replay state.

import { createHash, randomUUID } from 'node:crypto';
import type { LiveState } from '../shared/types.ts';
import type { Db } from './db.ts';

export const MAX_BRIEF_CHARS = 600;
export const MAX_BRIEF_REPLACEMENTS_PER_TURN = 4;

export interface TurnBrief {
  id: string;
  sessionId: string;
  turnKey: string;
  text: string;
  voiceRequested: boolean;
  targetDeviceId?: string;
  inputClientId?: string;
  replyDigest?: string;
  turnStartedAt?: number;
  turnAt?: number;
  createdAt: number;
}

export interface SubmitBriefResult {
  ok: boolean;
  replayed: boolean;
  text: string;
  replacesRemaining: number;
}

export interface TurnStartedEvent {
  turnStartedAt?: number;
}

export interface TurnEndedEvent {
  phase: LiveState['phase'];
  error?: string;
  pendingCount: number;
  lastTurnAt?: number;
  turnStartedAt?: number;
  lastTurnStartedAt?: number;
  reply?: string;
  interrupted?: boolean;
}

interface DraftRow {
  session_id: string;
  turn_key: string;
  draft_text: string | null;
  replacements: number;
  interrupted: number;
  input_client_id: string | null;
  device_id: string | null;
  voice_requested: number;
  updated_at: number;
}

interface QueuedInputRow {
  seq: number;
  session_id: string;
  input_client_id: string | null;
  device_id: string | null;
  voice_requested: number;
  created_at: number;
}

/**
 * Computes a deterministic 16-hex-char SHA-256 digest of a normalized assistant reply prefix
 * so clients can match manual `Speak` to the exact turn's brief (never mis-binding across turns).
 */
function replaceLoneSurrogates(raw: string): string {
  let out = '';
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = i + 1 < raw.length ? raw.charCodeAt(i + 1) : 0;
      if (next >= 0xdc00 && next <= 0xdfff) {
        out += raw[i] + raw[i + 1];
        i++;
      } else {
        out += '\uFFFD';
      }
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      out += '\uFFFD';
    } else {
      out += raw[i];
    }
  }
  return out;
}

/**
 * Computes a deterministic 16-hex-char SHA-256 digest of a normalized assistant reply.
 * Trims ASCII whitespace, caps raw UTF-16 code units at MAX_REPLY (30,000), replaces lone surrogates,
 * and collapses ASCII whitespace (`[ \t\r\n]+`), matching Swift `SuperspaceClient.replyDigest(for:)` bit-for-bit.
 */
export function computeReplyDigest(reply?: string): string | undefined {
  if (!reply) return undefined;
  const trimmed = reply.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, '');
  if (!trimmed) return undefined;
  const raw30k = replaceLoneSurrogates(trimmed.slice(0, 30_000));
  const normalized = raw30k.replace(/[ \t\r\n]+/g, ' ').replace(/^[ ]+|[ ]+$/g, '');
  if (!normalized) return undefined;
  return createHash('sha256').update(normalized, 'utf8').digest('hex').slice(0, 16);
}

function sanitizeBriefText(raw: string): string {
  // Remove fenced blocks, markdown formatting tokens, control characters, and collapse whitespace.
  const s = raw
    .replace(/```[\s\S]*?```/g, ' ')
    .replace(/<[^>]+>/g, ' ')
    .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
    .replace(/`([^`\n]+)`/g, '$1')
    .replace(/(\*\*|__|~~|\*)/g, '')
    .replace(/^[ \t]*#{1,6}[ \t]+/gm, '')
    .replace(/^[ \t]*>[ \t]?/gm, '')
    .replace(/^[ \t]*(?:[-*+•]|\d+\.)[ \t]+/gm, '');

  let clean = '';
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code >= 0x20 && code !== 0x7f) clean += s[i];
    else if (code === 0x0a || code === 0x0d || code === 0x09) clean += ' ';
  }
  return clean.replace(/\s+/g, ' ').trim();
}

export class BriefStore {
  private readonly db: Db;
  private readonly now: () => number;
  private readonly onCommitted?: (brief: TurnBrief) => void;

  constructor(opts: { db: Db; now?: () => number; onCommitted?: (brief: TurnBrief) => void }) {
    this.db = opts.db;
    this.now = opts.now ?? (() => Date.now());
    this.onCommitted = opts.onCommitted;
  }

  private getDraft(sessionId: string): DraftRow | undefined {
    return this.db.sql
      .prepare(
        `SELECT session_id, turn_key, draft_text, replacements, interrupted, input_client_id, device_id, voice_requested, updated_at
         FROM brief_drafts
         WHERE session_id = ?`,
      )
      .get(sessionId) as DraftRow | undefined;
  }

  private popQueuedInput(sessionId: string): QueuedInputRow | undefined {
    const row = this.db.sql
      .prepare(
        `SELECT seq, session_id, input_client_id, device_id, voice_requested, created_at
         FROM brief_input_queue
         WHERE session_id = ?
         ORDER BY seq ASC
         LIMIT 1`,
      )
      .get(sessionId) as QueuedInputRow | undefined;
    if (row) {
      this.db.sql.prepare('DELETE FROM brief_input_queue WHERE seq = ?').run(row.seq);
    }
    return row;
  }

  /**
   * Enqueues a user-submitted prompt's metadata (voice flag + designated device + clientId)
   * into the durable per-session FIFO input queue.
   *
   * - Never overwrites an already-active working turn's binding.
   * - Never clears an active turn's `interrupted` barrier.
   * - Deduplicates idempotent retries carrying the same `inputClientId`.
   * - Returns a rollback closure in case `driver.send` rejects the prompt before acceptance.
   */
  noteTurnInput(
    sessionId: string,
    opts: { inputClientId?: string; deviceId?: string; voiceRequested?: boolean },
  ): () => void {
    if (!sessionId) return () => {};
    const cid = opts.inputClientId?.trim() || null;
    const dev = opts.deviceId?.trim() || null;
    const voice = opts.voiceRequested === true ? 1 : 0;

    // Durable idempotent retry dedup surviving turn completion, active turns, and host restarts.
    if (cid) {
      const seen = this.db.sql
        .prepare('SELECT 1 FROM brief_seen_inputs WHERE session_id = ? AND input_client_id = ? LIMIT 1')
        .get(sessionId, cid);
      if (seen) return () => {};
      const active = this.getDraft(sessionId);
      if (active && active.input_client_id === cid) return () => {};
      const queued = this.db.sql
        .prepare('SELECT seq FROM brief_input_queue WHERE session_id = ? AND input_client_id = ? LIMIT 1')
        .get(sessionId, cid) as { seq: number } | undefined;
      if (queued) return () => {};
      this.db.sql
        .prepare('INSERT OR IGNORE INTO brief_seen_inputs (session_id, input_client_id, created_at) VALUES (?, ?, ?)')
        .run(sessionId, cid, this.now());
    }

    const inserted = this.db.sql
      .prepare(
        `INSERT INTO brief_input_queue (session_id, input_client_id, device_id, voice_requested, created_at)
         VALUES (?, ?, ?, ?, ?)`,
      )
      .run(sessionId, cid, dev, voice, this.now());
    const seq = Number(inserted.lastInsertRowid);

    // Keep queue bounded against pathological callers.
    this.db.sql
      .prepare(
        `DELETE FROM brief_input_queue
         WHERE session_id = ? AND seq NOT IN (
           SELECT seq FROM brief_input_queue WHERE session_id = ? ORDER BY seq DESC LIMIT 32
         )`,
      )
      .run(sessionId, sessionId);

    return () => {
      this.db.sql.prepare('DELETE FROM brief_input_queue WHERE seq = ?').run(seq);
      if (cid) {
        this.db.sql
          .prepare('DELETE FROM brief_seen_inputs WHERE session_id = ? AND input_client_id = ?')
          .run(sessionId, cid);
      }
    };
  }

  /**
   * Binds the initial prompt of a brand-new session created via `POST /api/sessions`
   * (where `driver.start` may have already emitted `turn-started` before returning `id`).
   */
  bindInitialSessionInput(
    sessionId: string,
    opts: { inputClientId?: string; deviceId?: string; voiceRequested?: boolean },
  ): void {
    if (!sessionId) return;
    const cid = opts.inputClientId?.trim() || null;
    if (cid) {
      const res = this.db.sql
        .prepare('INSERT OR IGNORE INTO brief_seen_inputs (session_id, input_client_id, created_at) VALUES (?, ?, ?)')
        .run(sessionId, cid, this.now());
      if (Number(res.changes) === 0) return;
    }
    const active = this.getDraft(sessionId);
    if (active && !active.input_client_id && !active.device_id && active.voice_requested === 0) {
      this.db.sql
        .prepare(
          `UPDATE brief_drafts
           SET input_client_id = ?, device_id = ?, voice_requested = ?, updated_at = ?
           WHERE session_id = ?`,
        )
        .run(
          cid,
          opts.deviceId?.trim() || null,
          opts.voiceRequested === true ? 1 : 0,
          this.now(),
          sessionId,
        );
      return;
    }
    // `cid` was already inserted into `brief_seen_inputs` above; enqueue directly without re-checking seen_inputs.
    this.db.sql
      .prepare(
        `INSERT INTO brief_input_queue (session_id, input_client_id, device_id, voice_requested, created_at)
         VALUES (?, ?, ?, ?, ?)`,
      )
      .run(sessionId, cid, opts.deviceId?.trim() || null, opts.voiceRequested === true ? 1 : 0, this.now());
  }

  /**
   * Authoritative hook called synchronously from `driver` when a backend turn starts (`phase === 'working'`),
   * BEFORE tool calls are dispatched and independent of UI update coalescing.
   */
  onTurnStarted(sessionId: string, ev: TurnStartedEvent): void {
    if (!sessionId) return;
    const ts = this.now();
    const turnKey = ev.turnStartedAt !== undefined ? `t-${ev.turnStartedAt}` : `turn-${ts}`;
    const existing = this.getDraft(sessionId);
    if (existing && existing.turn_key === turnKey) {
      // Same authoritative turn (e.g. duplicate event or host restart catch-up): preserve draft, budget, and interrupted state.
      return;
    }

    const bound = this.popQueuedInput(sessionId);
    this.db.sql
      .prepare(
        `INSERT INTO brief_drafts (
           session_id, turn_key, draft_text, replacements, interrupted,
           input_client_id, device_id, voice_requested, updated_at
         ) VALUES (?, ?, NULL, 0, 0, ?, ?, ?, ?)
         ON CONFLICT (session_id) DO UPDATE SET
           turn_key = excluded.turn_key,
           draft_text = NULL,
           replacements = 0,
           interrupted = 0,
           input_client_id = excluded.input_client_id,
           device_id = excluded.device_id,
           voice_requested = excluded.voice_requested,
           updated_at = excluded.updated_at`,
      )
      .run(
        sessionId,
        turnKey,
        bound?.input_client_id ?? null,
        bound?.device_id ?? null,
        bound?.voice_requested ?? 0,
        ts,
      );
  }

  /**
   * Authoritative cancellation barrier called from `driver.interrupt` and `driver.stop`
   * (covering HTTP `/interrupt`, `/stop`, goal cancellation, and tool-loop cancellation).
   * Persisted in SQLite so late tool calls or host restarts can never commit an interrupted turn.
   */
  markInterrupted(sessionId: string): void {
    if (!sessionId) return;
    const ts = this.now();
    const existing = this.getDraft(sessionId);
    if (existing) {
      this.db.sql
        .prepare(
          `UPDATE brief_drafts
           SET interrupted = 1, draft_text = NULL, updated_at = ?
           WHERE session_id = ?`,
        )
        .run(ts, sessionId);
    } else {
      const sentinelKey = `int-${ts}`;
      this.db.sql
        .prepare(
          `INSERT INTO brief_drafts (
             session_id, turn_key, draft_text, replacements, interrupted,
             input_client_id, device_id, voice_requested, updated_at
           ) VALUES (?, ?, NULL, 0, 1, NULL, NULL, 0, ?)`,
        )
        .run(sessionId, sentinelKey, ts);
    }
  }

  /**
   * Records or updates an agent-authored spoken brief draft for the session's active turn.
   * Replay-safe by `callKey`, durably bounded to `MAX_BRIEF_REPLACEMENTS_PER_TURN` replacements per turn
   * (surviving host restarts), and NEVER emits playback until authoritative clean turn completion.
   */
  submitDraft(sessionId: string, callKey: string, rawText: string): SubmitBriefResult {
    if (!sessionId) throw new Error('Missing session id.');
    if (!callKey) throw new Error('Missing call key.');

    // Replay protection: if this exact tool call already succeeded, return idempotently.
    const existingCall = this.db.sql
      .prepare('SELECT text, turn_key FROM brief_calls WHERE call_key = ?')
      .get(callKey) as { text: string; turn_key: string } | undefined;
    if (existingCall) {
      const countRow = this.db.sql
        .prepare('SELECT COUNT(*) AS cnt FROM brief_calls WHERE session_id = ? AND turn_key = ?')
        .get(sessionId, existingCall.turn_key) as { cnt: number } | undefined;
      const usedCalls = Number(countRow?.cnt ?? 1);
      const replacementsUsed = Math.max(0, usedCalls - 1);
      return {
        ok: true,
        replayed: true,
        text: existingCall.text,
        replacesRemaining: Math.max(0, MAX_BRIEF_REPLACEMENTS_PER_TURN - replacementsUsed),
      };
    }

    const cleaned = sanitizeBriefText(rawText);
    if (!cleaned) {
      throw new Error('Provide a short plain-text brief (25–60 words) describing the outcome and whether anything needs the user.');
    }
    if (cleaned.length > MAX_BRIEF_CHARS) {
      throw new Error(`Brief exceeds ${MAX_BRIEF_CHARS} characters (keep it concise, 25–60 words of plain spoken text).`);
    }

    const ts = this.now();
    let draft = this.getDraft(sessionId);
    if (!draft) {
      // Fallback if a tool call arrived on a backend turn that did not emit a separate `working` start record.
      const bound = this.popQueuedInput(sessionId);
      const turnKey = `turn-${ts}`;
      this.db.sql
        .prepare(
          `INSERT INTO brief_drafts (
             session_id, turn_key, draft_text, replacements, interrupted,
             input_client_id, device_id, voice_requested, updated_at
           ) VALUES (?, ?, NULL, 0, 0, ?, ?, ?, ?)`,
        )
        .run(
          sessionId,
          turnKey,
          bound?.input_client_id ?? null,
          bound?.device_id ?? null,
          bound?.voice_requested ?? 0,
          ts,
        );
      draft = this.getDraft(sessionId)!;
    }

    if (draft.interrupted === 1) {
      throw new Error('This turn was interrupted; brief discarded.');
    }

    // Durable replacement budget from SQLite `brief_calls` (survives host restarts!).
    const priorRow = this.db.sql
      .prepare('SELECT COUNT(*) AS cnt FROM brief_calls WHERE session_id = ? AND turn_key = ?')
      .get(sessionId, draft.turn_key) as { cnt: number } | undefined;
    const priorCount = Number(priorRow?.cnt ?? 0);
    if (priorCount >= MAX_BRIEF_REPLACEMENTS_PER_TURN + 1) {
      throw new Error(`At most ${MAX_BRIEF_REPLACEMENTS_PER_TURN + 1} submit_brief calls are allowed per turn.`);
    }

    const nextReplacements = priorCount; // 0 for first call, 1..4 for replacements
    this.db.sql
      .prepare('INSERT INTO brief_calls (call_key, session_id, turn_key, text, created_at) VALUES (?, ?, ?, ?, ?)')
      .run(callKey, sessionId, draft.turn_key, cleaned, ts);

    this.db.sql
      .prepare(
        `UPDATE brief_drafts
         SET draft_text = ?, replacements = ?, updated_at = ?
         WHERE session_id = ?`,
      )
      .run(cleaned, nextReplacements, ts, sessionId);

    return {
      ok: true,
      replayed: false,
      text: cleaned,
      replacesRemaining: Math.max(0, MAX_BRIEF_REPLACEMENTS_PER_TURN - nextReplacements),
    };
  }

  /**
   * Authoritative hook called synchronously from `driver` when a backend turn ends or clears pending approvals.
   * Commits a turn's durable draft brief ONLY on clean completion without error, interruption, exit, or pending approvals.
   */
  onTurnEnded(sessionId: string, ev: TurnEndedEvent): TurnBrief | null {
    if (!sessionId) return null;

    if (ev.phase === 'exited' || ev.error) {
      this.db.sql.prepare('DELETE FROM brief_drafts WHERE session_id = ?').run(sessionId);
      if (ev.phase === 'exited') {
        this.db.sql.prepare('DELETE FROM brief_input_queue WHERE session_id = ?').run(sessionId);
      }
      return null;
    }

    if (ev.pendingCount > 0) {
      // Hold uncommitted draft while waiting on real host approvals/questions.
      return null;
    }

    const draft = this.getDraft(sessionId);
    if (!draft) return null;

    // Clear active turn state now that the turn has settled.
    this.db.sql.prepare('DELETE FROM brief_drafts WHERE session_id = ?').run(sessionId);

    if (draft.interrupted === 1 || ev.interrupted === true) {
      return null;
    }
    if (!draft.draft_text) {
      return null;
    }

    const commitKey = ev.lastTurnAt !== undefined ? `done-${ev.lastTurnAt}` : draft.turn_key;
    const ts = this.now();
    const turnAt = ev.lastTurnAt ?? ts;
    const parsedDraftStart = draft.turn_key.startsWith('t-') ? Number(draft.turn_key.slice(2)) : undefined;
    const turnStartedAt = ev.lastTurnStartedAt ?? ev.turnStartedAt ?? (Number.isFinite(parsedDraftStart) ? parsedDraftStart : undefined);
    const id = `brief_${randomUUID().replace(/-/g, '').slice(0, 12)}`;
    const replyDigest = computeReplyDigest(ev.reply);

    const brief: TurnBrief = {
      id,
      sessionId,
      turnKey: commitKey,
      text: draft.draft_text,
      voiceRequested: draft.voice_requested === 1,
      ...(draft.device_id ? { targetDeviceId: draft.device_id } : {}),
      ...(draft.input_client_id ? { inputClientId: draft.input_client_id } : {}),
      ...(replyDigest ? { replyDigest } : {}),
      ...(turnStartedAt !== undefined ? { turnStartedAt } : {}),
      turnAt,
      createdAt: ts,
    };

    const inserted = this.db.sql
      .prepare(
        `INSERT OR IGNORE INTO turn_briefs (
           id, session_id, turn_key, text, voice_requested, target_device_id, input_client_id, reply_digest, turn_started_at, turn_at, created_at
         ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(
        brief.id,
        brief.sessionId,
        brief.turnKey,
        brief.text,
        brief.voiceRequested ? 1 : 0,
        brief.targetDeviceId ?? null,
        brief.inputClientId ?? null,
        brief.replyDigest ?? null,
        brief.turnStartedAt ?? null,
        brief.turnAt ?? null,
        brief.createdAt,
      );

    if (Number(inserted.changes) === 0) {
      return null;
    }

    this.onCommitted?.(brief);
    return brief;
  }

  /**
   * Reconciles persisted in-flight drafts against the runner's replayed state on host restart/attach.
   * - Verifies turn identity (`lastTurnStartedAt`) before committing an offline completion so an older
   *   draft from Turn A can NEVER be committed with a later offline Turn B's timestamp/digest.
   * - If a new working turn started while offline, rotates cleanly so it never inherits an older turn's draft/budget.
   */
  reconcileOnAttach(sessionId: string, ev: TurnEndedEvent): TurnBrief | null {
    if (!sessionId) return null;
    if (ev.phase === 'working') {
      const nextKey = ev.turnStartedAt !== undefined ? `t-${ev.turnStartedAt}` : undefined;
      const existing = this.getDraft(sessionId);
      if (existing && nextKey && existing.turn_key !== nextKey) {
        // Offline progression rotated into a newer working turn: purge stale queued inputs before starting it
        // so it never inherits pre-restart metadata from an intermediate offline turn.
        this.db.sql.prepare('DELETE FROM brief_input_queue WHERE session_id = ?').run(sessionId);
      }
      this.onTurnStarted(sessionId, { turnStartedAt: ev.turnStartedAt });
      return null;
    }
    if (ev.phase === 'exited') {
      return this.onTurnEnded(sessionId, ev);
    }
    if (ev.phase === 'idle') {
      const draft = this.getDraft(sessionId);
      if (!draft) return null;
      const expectedKey = ev.lastTurnStartedAt !== undefined ? `t-${ev.lastTurnStartedAt}` : undefined;
      if (!expectedKey || draft.turn_key !== expectedKey) {
        // Offline turn progression moved past this persisted draft (or turn identity cannot be confirmed):
        // discard stale draft and stale queued inputs predating the completed turn rather than mis-binding.
        this.db.sql.prepare('DELETE FROM brief_drafts WHERE session_id = ?').run(sessionId);
        if (ev.lastTurnAt !== undefined) {
          this.db.sql
            .prepare('DELETE FROM brief_input_queue WHERE session_id = ? AND created_at <= ?')
            .run(sessionId, ev.lastTurnAt);
        }
        return null;
      }
      return this.onTurnEnded(sessionId, ev);
    }
    return null;
  }

  /** Lists durable committed briefs for a session (newest first). */
  listForSession(sessionId: string, limit = 50): TurnBrief[] {
    const capped = Math.max(1, Math.min(200, Math.floor(limit)));
    const rows = this.db.sql
      .prepare(
        `SELECT id, session_id, turn_key, text, voice_requested, target_device_id, input_client_id, reply_digest, turn_started_at, turn_at, created_at
         FROM turn_briefs
         WHERE session_id = ?
         ORDER BY created_at DESC
         LIMIT ?`,
      )
      .all(sessionId, capped) as Array<{
      id: string;
      session_id: string;
      turn_key: string;
      text: string;
      voice_requested: number;
      target_device_id: string | null;
      input_client_id: string | null;
      reply_digest: string | null;
      turn_started_at: number | null;
      turn_at: number | null;
      created_at: number;
    }>;

    return rows.map((r) => ({
      id: r.id,
      sessionId: r.session_id,
      turnKey: r.turn_key,
      text: r.text,
      voiceRequested: r.voice_requested === 1,
      ...(r.target_device_id ? { targetDeviceId: r.target_device_id } : {}),
      ...(r.input_client_id ? { inputClientId: r.input_client_id } : {}),
      ...(r.reply_digest ? { replyDigest: r.reply_digest } : {}),
      ...(r.turn_started_at !== null ? { turnStartedAt: r.turn_started_at } : {}),
      ...(r.turn_at !== null ? { turnAt: r.turn_at } : {}),
      createdAt: r.created_at,
    }));
  }

  latestForSession(sessionId: string): TurnBrief | null {
    return this.listForSession(sessionId, 1)[0] ?? null;
  }

  /** Returns the latest committed TurnBrief per session in one query (for host flow projections). */
  latestBySession(): Map<string, TurnBrief> {
    const rows = this.db.sql
      .prepare(
        `SELECT b.id, b.session_id, b.turn_key, b.text, b.voice_requested, b.target_device_id, b.input_client_id, b.reply_digest, b.turn_started_at, b.turn_at, b.created_at
         FROM turn_briefs b
         INNER JOIN (
           SELECT session_id, MAX(created_at) AS max_created_at
           FROM turn_briefs
           GROUP BY session_id
         ) latest ON b.session_id = latest.session_id AND b.created_at = latest.max_created_at
         ORDER BY b.rowid DESC`,
      )
      .all() as Array<{
      id: string;
      session_id: string;
      turn_key: string;
      text: string;
      voice_requested: number;
      target_device_id: string | null;
      input_client_id: string | null;
      reply_digest: string | null;
      turn_started_at: number | null;
      turn_at: number | null;
      created_at: number;
    }>;

    const out = new Map<string, TurnBrief>();
    for (const r of rows) {
      if (out.has(r.session_id)) continue;
      out.set(r.session_id, {
        id: r.id,
        sessionId: r.session_id,
        turnKey: r.turn_key,
        text: r.text,
        voiceRequested: r.voice_requested === 1,
        ...(r.target_device_id ? { targetDeviceId: r.target_device_id } : {}),
        ...(r.input_client_id ? { inputClientId: r.input_client_id } : {}),
        ...(r.reply_digest ? { replyDigest: r.reply_digest } : {}),
        ...(r.turn_started_at !== null ? { turnStartedAt: r.turn_started_at } : {}),
        ...(r.turn_at !== null ? { turnAt: r.turn_at } : {}),
        createdAt: r.created_at,
      });
    }
    return out;
  }
}
