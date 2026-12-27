// Canonical inline cross-model @mention handle catalog, parser, and composer autocomplete matcher.
// Shared byte-for-byte between the host (server/mentions.ts), Web UI, and native Swift clients.

import type { BackendId } from './types.ts';

export interface MentionHandleSpec {
  /** Canonical display handle, e.g. '@Codex'. */
  handle: string;
  /** Lowercase handle without '@', e.g. 'codex'. */
  alias: string;
  /** Backing Superspace backend id. */
  backend: BackendId;
  /** Optional model hint resolved against the backend's model catalog (e.g. 'opus', 'astra', 'pro'). */
  modelHint?: string;
  /** Concise human-readable description for autocomplete UI. */
  description: string;
}

export interface MentionTarget {
  handle: string;
  backend: BackendId;
  modelHint?: string;
}

export interface ParsedLeadingMentions {
  targets: MentionTarget[];
  question: string;
  rawInput: string;
}

export interface MentionQueryMatch {
  startIndex: number;
  query: string;
  candidates: MentionHandleSpec[];
}

export const MAX_INLINE_MENTION_TARGETS = 2;

/** Canonical catalog of supported inline @model handles. */
export const MENTION_HANDLES: readonly MentionHandleSpec[] = [
  { handle: '@Claude', alias: 'claude', backend: 'claude', description: 'Claude Code · default model' },
  { handle: '@Opus', alias: 'opus', backend: 'claude', modelHint: 'opus', description: 'Claude Opus' },
  { handle: '@Sonnet', alias: 'sonnet', backend: 'claude', modelHint: 'sonnet', description: 'Claude Sonnet' },
  { handle: '@Codex', alias: 'codex', backend: 'codex', description: 'Codex · default model' },
  { handle: '@Astra', alias: 'astra', backend: 'codex', modelHint: 'astra', description: 'Codex Astra' },
  { handle: '@Sol', alias: 'sol', backend: 'codex', modelHint: 'sol', description: 'Codex Sol' },
  { handle: '@Gemini', alias: 'gemini', backend: 'antigravity', description: 'Gemini · Antigravity' },
  { handle: '@Antigravity', alias: 'antigravity', backend: 'antigravity', description: 'Antigravity · Gemini' },
  { handle: '@Pro', alias: 'pro', backend: 'antigravity', modelHint: 'pro', description: 'Gemini Pro' },
  { handle: '@Flash', alias: 'flash', backend: 'antigravity', modelHint: 'flash', description: 'Gemini Flash' },
] as const;

const MENTION_BY_ALIAS = new Map<string, MentionHandleSpec>(
  MENTION_HANDLES.map((spec) => [spec.alias, spec]),
);

function targetKey(spec: Pick<MentionHandleSpec, 'backend' | 'modelHint'>): string {
  return `${spec.backend}:${spec.modelHint ?? ''}`;
}

/** Looks up a canonical mention handle spec by '@Handle' or 'handle' (case-insensitive). */
export function lookupMentionHandle(rawToken: string): MentionHandleSpec | undefined {
  const cleaned = rawToken.trim().replace(/^@/, '').toLowerCase();
  return cleaned ? MENTION_BY_ALIAS.get(cleaned) : undefined;
}

const LEADING_HANDLE_RE = /^@([A-Za-z][A-Za-z0-9_-]*)(?:[:,])?(?:\s+|$)/;

/**
 * Parses 1 or 2 consecutive leading `@Handle` tokens at the start of trimmed text,
 * followed by optional `:` or `,`, required whitespace, and a non-empty question.
 *
 * Rejects emails (`a@codex.com`), dotted domains (`@codex.com`), mid-sentence mentions,
 * unknown `@handles` (`@MainActor`), and bare `@Codex` without a question.
 * Deduplicates by `(backend, modelHint)` and caps at 2 targets per turn.
 */
export function parseLeadingMentions(raw: string): ParsedLeadingMentions | null {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed.startsWith('@')) return null;

  const targets: MentionTarget[] = [];
  const seenKeys = new Set<string>();
  let pos = 0;

  while (pos < trimmed.length) {
    const slice = trimmed.slice(pos);
    const match = LEADING_HANDLE_RE.exec(slice);
    if (!match) break;

    const alias = match[1]!.toLowerCase();
    const spec = MENTION_BY_ALIAS.get(alias);
    if (!spec) {
      // Unknown leading handle: reject completely if no valid target matched yet;
      // otherwise stop consuming handles so `@MainActor` remains part of the question.
      if (targets.length === 0) return null;
      break;
    }

    const key = targetKey(spec);
    if (!seenKeys.has(key) && targets.length < MAX_INLINE_MENTION_TARGETS) {
      seenKeys.add(key);
      targets.push({
        handle: spec.handle,
        backend: spec.backend,
        ...(spec.modelHint ? { modelHint: spec.modelHint } : {}),
      });
    }

    pos += match[0].length;
  }

  if (targets.length === 0) return null;
  const question = trimmed.slice(pos).trim();
  if (!question) return null;

  return {
    targets,
    question,
    rawInput: raw,
  };
}

const FIRST_QUERY_RE = /^(\s*)@([A-Za-z0-9_-]*)$/;
const SECOND_QUERY_RE = /^(\s*@([A-Za-z][A-Za-z0-9_-]*)(?:[:,])?\s+)@([A-Za-z0-9_-]*)$/;

function filterMentionCandidates(query: string, excludeKey?: string): MentionHandleSpec[] {
  const q = query.toLowerCase();
  const pool = excludeKey
    ? MENTION_HANDLES.filter((spec) => targetKey(spec) !== excludeKey)
    : [...MENTION_HANDLES];

  if (!q) return pool;

  const startsAlias: MentionHandleSpec[] = [];
  const startsBackend: MentionHandleSpec[] = [];
  const includes: MentionHandleSpec[] = [];

  for (const spec of pool) {
    if (spec.alias.startsWith(q)) {
      startsAlias.push(spec);
    } else if (spec.backend.startsWith(q)) {
      startsBackend.push(spec);
    } else if (spec.alias.includes(q) || spec.description.toLowerCase().includes(q)) {
      includes.push(spec);
    }
  }

  return [...startsAlias, ...startsBackend, ...includes];
}

/**
 * Matches a live `@` model autocomplete query at the caret position.
 * Only triggers at the start of the composer input, or right after whitespace following
 * one valid leading `@Handle` (never mid-sentence, never for a 3rd handle, never inside emails).
 */
export function matchMentionQuery(textBeforeCaret: string): MentionQueryMatch | null {
  if (typeof textBeforeCaret !== 'string' || !textBeforeCaret.includes('@')) return null;

  const first = FIRST_QUERY_RE.exec(textBeforeCaret);
  if (first) {
    const startIndex = first[1]!.length;
    const query = first[2]!;
    const candidates = filterMentionCandidates(query);
    if (candidates.length === 0) return null;
    return { startIndex, query, candidates };
  }

  const second = SECOND_QUERY_RE.exec(textBeforeCaret);
  if (second) {
    const firstSpec = MENTION_BY_ALIAS.get(second[2]!.toLowerCase());
    if (!firstSpec) return null;
    const startIndex = second[1]!.length;
    const query = second[3]!;
    const candidates = filterMentionCandidates(query, targetKey(firstSpec));
    if (candidates.length === 0) return null;
    return { startIndex, query, candidates };
  }

  return null;
}
