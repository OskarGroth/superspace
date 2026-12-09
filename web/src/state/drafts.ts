// Safe local-only composer draft + attachment transfer across explicit in-thread carry-overs
// and per-file diff review comments.
// Never auto-sends and never overwrites a non-empty draft already present in the target composer.
// Supports both unmounted targets (stashed until mount) and already-mounted targets (notified live).

import type { Attachment } from '../../../shared/types.ts';

export interface CarryDraft {
  text: string;
  attachments: Attachment[];
}

export interface ReviewCommentInput {
  path: string;
  prevPath?: string;
  scopeLabel: string;
  snapshotRef?: string;
  lineNumber?: number;
  lineSide?: 'old' | 'new';
  lineSnippet?: string;
  comment: string;
}

type DraftReceiver = (draft: CarryDraft) => boolean;
type ReviewDraftReceiver = (text: string) => boolean;

const MAX_PENDING_SESSIONS = 32;
const MAX_REVIEW_STASH_CHARS = 32 * 1024;
const DRAFT_KEY_PREFIX = 'superspace:draft:v1:';
const MAX_STORED_DRAFTS = 24;
const MAX_STORED_DRAFT_CHARS = 32 * 1024;

function storageOf(): Storage | undefined {
  try {
    return typeof window !== 'undefined' && window.localStorage ? window.localStorage : undefined;
  } catch {
    return undefined;
  }
}

function readStoredDraft(sessionId: string): string | undefined {
  const ls = storageOf();
  if (!ls) return undefined;
  try {
    const raw = ls.getItem(`${DRAFT_KEY_PREFIX}${sessionId}`);
    if (!raw) return undefined;
    const parsed = JSON.parse(raw) as { text?: unknown } | null;
    if (parsed && typeof parsed.text === 'string' && parsed.text.trim()) {
      return parsed.text.slice(0, MAX_STORED_DRAFT_CHARS);
    }
    return undefined;
  } catch {
    return undefined;
  }
}

function writeStoredDraft(sessionId: string, text: string): void {
  const ls = storageOf();
  if (!ls) return;
  const key = `${DRAFT_KEY_PREFIX}${sessionId}`;
  try {
    if (!text.trim()) {
      ls.removeItem(key);
      return;
    }
    ls.setItem(key, JSON.stringify({ text: text.slice(0, MAX_STORED_DRAFT_CHARS), at: Date.now() }));
    // Prune oldest per-session keys only if over the cap (never touches unrelated sessions still within cap).
    const keys: { key: string; at: number }[] = [];
    for (let i = 0; i < ls.length; i++) {
      const k = ls.key(i);
      if (!k || !k.startsWith(DRAFT_KEY_PREFIX)) continue;
      let at = 0;
      try {
        const parsed = JSON.parse(ls.getItem(k) ?? '') as { at?: unknown } | null;
        if (parsed && typeof parsed.at === 'number') at = parsed.at;
      } catch {
        // corrupt entry gets evicted first
      }
      keys.push({ key: k, at });
    }
    if (keys.length > MAX_STORED_DRAFTS) {
      keys.sort((a, b) => a.at - b.at);
      for (const old of keys.slice(0, keys.length - MAX_STORED_DRAFTS)) {
        if (old.key !== key) ls.removeItem(old.key);
      }
    }
  } catch {
    // Private browsing or quota limits: keep in-memory drafts working silently.
  }
}

function removeStoredDraft(sessionId: string): void {
  const ls = storageOf();
  if (!ls) return;
  try {
    ls.removeItem(`${DRAFT_KEY_PREFIX}${sessionId}`);
  } catch {
    // ignore
  }
}

const pendingDrafts = new Map<string, CarryDraft>();
const mountedReceivers = new Map<string, Set<DraftReceiver>>();

const pendingReviewDrafts = new Map<string, string>();
const mountedReviewReceivers = new Map<string, Set<ReviewDraftReceiver>>();
const savedComposerDrafts = new Map<string, CarryDraft>();
const unfinishedFileComments = new Map<string, string>();
const MAX_FILE_COMMENT_DRAFTS = 64;

const BIDI_CONTROLS = /[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/g;

/**
 * Strips control characters, newlines, and Unicode bidi overrides from a file path or label so
 * untrusted repository filenames cannot spoof composer controls, slash commands, or markdown.
 */
export function sanitizeReviewPath(raw: string): string {
  let out = '';
  let prevWasSpace = false;
  for (let i = 0; i < raw.length; i++) {
    const code = raw.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) {
      if (!prevWasSpace) {
        out += ' ';
        prevWasSpace = true;
      }
      continue;
    }
    const ch = raw[i];
    out += ch === '`' ? "'" : ch;
    prevWasSpace = false;
  }
  const cleaned = out.replace(BIDI_CONTROLS, '').trim();
  return cleaned.length > 240 ? `${cleaned.slice(0, 239)}…` : cleaned;
}

/** Formats a human review comment with file/line/scope/snapshot metadata as plain data (never auto-sends). */
export function formatReviewComment(input: ReviewCommentInput): string | undefined {
  const comment = input.comment.trim();
  if (!comment) return undefined;
  const safePath = sanitizeReviewPath(input.path) || '(file)';
  const safePrev = input.prevPath ? sanitizeReviewPath(input.prevPath) : undefined;
  const safeScope = sanitizeReviewPath(input.scopeLabel) || 'Working tree';
  const safeSnap = input.snapshotRef ? sanitizeReviewPath(input.snapshotRef) : undefined;
  const hasLine = typeof input.lineNumber === 'number' && Number.isInteger(input.lineNumber) && input.lineNumber > 0;
  const linePart = hasLine ? `:${input.lineNumber}${input.lineSide === 'old' ? ' (old)' : ''}` : '';
  const renamePart = safePrev && safePrev !== safePath ? ` (renamed from \`${safePrev}\`)` : '';
  const metaPart = safeSnap ? `${safeScope} · ${safeSnap}` : safeScope;
  const snippet = hasLine && input.lineSnippet ? sanitizeReviewPath(input.lineSnippet).slice(0, 120) : '';
  const quoteLine = snippet ? `> ${snippet}\n` : '';
  return `Review note on \`${safePath}${linePart}\`${renamePart} [${metaPart}]:\n${quoteLine}${comment}`;
}

/** Registers a mounted composer to receive carried drafts live (returns unsubscribe). */
export function subscribeCarryDraft(sessionId: string, receiver: DraftReceiver): () => void {
  let set = mountedReceivers.get(sessionId);
  if (!set) {
    set = new Set();
    mountedReceivers.set(sessionId, set);
  }
  set.add(receiver);
  return () => {
    set?.delete(receiver);
    if (set?.size === 0) mountedReceivers.delete(sessionId);
  };
}

/** Registers a mounted composer to receive appended review notes live (returns unsubscribe). */
export function subscribeReviewDraft(sessionId: string, receiver: ReviewDraftReceiver): () => void {
  let set = mountedReviewReceivers.get(sessionId);
  if (!set) {
    set = new Set();
    mountedReviewReceivers.set(sessionId, set);
  }
  set.add(receiver);
  return () => {
    set?.delete(receiver);
    if (set?.size === 0) mountedReviewReceivers.delete(sessionId);
  };
}

/**
 * Transfers an unsent draft to `targetSessionId`:
 * - If a target composer is already mounted (e.g. split pane), offers it directly and returns
 *   `true` ONLY if an empty target accepted it (returning `false` if the target already had a draft).
 * - Otherwise stashes it for consumption on mount and returns `true`.
 */
export function deliverCarryDraft(targetSessionId: string, draft: CarryDraft): boolean {
  if (!targetSessionId) return false;
  if (!draft.text.trim() && draft.attachments.length === 0) return false;
  const copy: CarryDraft = {
    text: draft.text,
    attachments: draft.attachments.map((a) => ({ ...a })),
  };
  const receivers = mountedReceivers.get(targetSessionId);
  if (receivers && receivers.size > 0) {
    for (const fn of receivers) {
      if (fn(copy)) return true;
    }
    return false;
  }
  if (pendingDrafts.has(targetSessionId)) return false;
  pendingDrafts.set(targetSessionId, copy);
  if (pendingDrafts.size > 16) {
    const oldest = pendingDrafts.keys().next().value;
    if (oldest) pendingDrafts.delete(oldest);
  }
  return true;
}

/** Stashes unsent draft text + attachments for `targetSessionId` after an explicit carry-over switch. */
export function stashCarryDraft(targetSessionId: string, draft: CarryDraft): void {
  void deliverCarryDraft(targetSessionId, draft);
}

/** Non-destructive read of a stashed carry draft (call `clearCarryDraft` only after acceptance). */
export function peekCarryDraft(sessionId: string): CarryDraft | undefined {
  return pendingDrafts.get(sessionId);
}

/** Clears a stashed carry draft after the composer confirms acceptance. */
export function clearCarryDraft(sessionId: string): void {
  pendingDrafts.delete(sessionId);
}

/** One-shot read-and-clear of a carried draft for `sessionId`. */
export function takeCarryDraft(sessionId: string): CarryDraft | undefined {
  const draft = pendingDrafts.get(sessionId);
  if (draft !== undefined) pendingDrafts.delete(sessionId);
  return draft;
}

/**
 * Appends a human review note to `targetSessionId`'s composer without overwriting any existing
 * unsent text or attachments:
 * - If a composer is mounted, delivers immediately (`'delivered'`).
 * - Otherwise queues/joins into a per-session stash (`'queued'`) until the composer mounts
 *   and acknowledges acceptance.
 */
export function appendReviewDraft(targetSessionId: string, text: string): 'delivered' | 'queued' | 'rejected' {
  const trimmed = text.trim();
  if (!targetSessionId || !trimmed) return 'rejected';
  const receivers = mountedReviewReceivers.get(targetSessionId);
  if (receivers && receivers.size > 0) {
    for (const fn of receivers) {
      if (fn(trimmed)) return 'delivered';
    }
  }
  const existing = pendingReviewDrafts.get(targetSessionId);
  if (existing === undefined && pendingReviewDrafts.size >= MAX_PENDING_SESSIONS) {
    return 'rejected';
  }
  const next = existing ? `${existing}\n\n${trimmed}` : trimmed;
  if (next.length > MAX_REVIEW_STASH_CHARS) return 'rejected';
  pendingReviewDrafts.set(targetSessionId, next);
  return 'queued';
}

/** Non-destructive read of stashed review notes (call `clearReviewDraft` only after acceptance). */
export function peekReviewDraft(sessionId: string): string | undefined {
  return pendingReviewDrafts.get(sessionId);
}

/** Clears stashed review notes after the composer confirms acceptance. */
export function clearReviewDraft(sessionId: string): void {
  pendingReviewDrafts.delete(sessionId);
}

/** Preserves unsent composer text + attachments across temporary unmounts and page reloads (per-session storage key so tabs never overwrite unrelated drafts). */
export function saveComposerDraft(sessionId: string, draft: CarryDraft): void {
  if (!sessionId) return;
  if (!draft.text.trim() && draft.attachments.length === 0) {
    savedComposerDrafts.delete(sessionId);
    removeStoredDraft(sessionId);
    return;
  }
  savedComposerDrafts.delete(sessionId);
  savedComposerDrafts.set(sessionId, {
    text: draft.text,
    attachments: draft.attachments.map((a) => ({ ...a })),
  });
  while (savedComposerDrafts.size > MAX_STORED_DRAFTS) {
    const oldest = savedComposerDrafts.keys().next().value;
    if (oldest === undefined) break;
    savedComposerDrafts.delete(oldest);
  }
  writeStoredDraft(sessionId, draft.text);
}

/** Restores (non-destructively) any preserved composer draft for `sessionId`. When localStorage is available, storage is authoritative for text so cross-tab edits/clears are never overwritten by stale memory. */
export function peekSavedComposerDraft(sessionId: string): CarryDraft | undefined {
  if (!sessionId) return undefined;
  const mem = savedComposerDrafts.get(sessionId);
  const ls = storageOf();
  if (ls) {
    const storedText = readStoredDraft(sessionId);
    const attachments = mem?.attachments.map((a) => ({ ...a })) ?? [];
    if (!storedText && attachments.length === 0) {
      savedComposerDrafts.delete(sessionId);
      return undefined;
    }
    return { text: storedText ?? '', attachments };
  }
  return mem
    ? { text: mem.text, attachments: mem.attachments.map((a) => ({ ...a })) }
    : undefined;
}

/** Clears any preserved composer draft for `sessionId` (called on send or explicit clear). */
export function clearSavedComposerDraft(sessionId: string): void {
  if (!sessionId) return;
  savedComposerDrafts.delete(sessionId);
  removeStoredDraft(sessionId);
}

/** Reads an unfinished per-file comment draft (survives Changes unmount on capacity-1 viewports). */
export function getFileCommentDraft(key: string): string {
  return unfinishedFileComments.get(key) ?? '';
}

/**
 * Persists an unfinished per-file comment draft across Changes unmount/remount without evicting
 * existing drafts. Returns `false` if the 64-draft cap is reached so callers can warn the user.
 */
export function setFileCommentDraft(key: string, text: string): boolean {
  if (!key) return false;
  if (!text) {
    unfinishedFileComments.delete(key);
    return true;
  }
  if (!unfinishedFileComments.has(key) && unfinishedFileComments.size >= MAX_FILE_COMMENT_DRAFTS) {
    return false;
  }
  unfinishedFileComments.set(key, text);
  return true;
}

/** Clears an unfinished per-file comment draft after submit or explicit cancel. */
export function clearFileCommentDraft(key: string): void {
  unfinishedFileComments.delete(key);
}
