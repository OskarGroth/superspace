import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { BriefStore, computeReplyDigest, MAX_BRIEF_REPLACEMENTS_PER_TURN, type TurnBrief } from '../server/briefs.ts';
import { Db } from '../server/db.ts';

describe('BriefStore (host-owned turn-linked spoken briefs)', () => {
  const dirs: string[] = [];

  afterEach(() => {
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  function makeStore() {
    const dir = mkdtempSync(join(tmpdir(), 'superspace-briefs-'));
    dirs.push(dir);
    const db = new Db(join(dir, 'superspace.db'));
    let clock = 1_700_000_000_000;
    const committed: TurnBrief[] = [];
    const store = new BriefStore({
      db,
      now: () => (clock += 100),
      onCommitted: (b) => committed.push(b),
    });
    return { dir, db, store, committed, setClock: (v: number) => (clock = v), getClock: () => clock };
  }

  it('commits cleanly on turn end with FIFO queued input isolation, replyDigest, dedup, and bounded replacement', () => {
    const { store, committed } = makeStore();

    // Prompt A from Mac A (voice prompt)
    store.noteTurnInput('s1', { inputClientId: 'cid-a', deviceId: 'mac-a', voiceRequested: true });
    // Retry of Prompt A with same clientId is deduplicated
    store.noteTurnInput('s1', { inputClientId: 'cid-a', deviceId: 'mac-a', voiceRequested: true });

    // Turn A starts and pops Prompt A
    store.onTurnStarted('s1', { turnStartedAt: 1000 });

    // Prompt B arrives while Turn A is still working (typed from Mac B) -> queued, NEVER overwrites Turn A!
    store.noteTurnInput('s1', { inputClientId: 'cid-b', deviceId: 'mac-b', voiceRequested: false });

    // First brief draft on Turn A
    const r1 = store.submitDraft('s1', 'call-1', '**Done.** Fixed the build — ready to deploy.');
    expect(r1.ok).toBe(true);
    expect(r1.replayed).toBe(false);
    expect(r1.text).toBe('Done. Fixed the build — ready to deploy.');
    expect(r1.replacesRemaining).toBe(MAX_BRIEF_REPLACEMENTS_PER_TURN);

    // Replay of call-1 is idempotent
    const r1Replay = store.submitDraft('s1', 'call-1', 'ignored');
    expect(r1Replay.replayed).toBe(true);
    expect(r1Replay.text).toBe(r1.text);

    // Replace draft up to budget (4 replacements)
    for (let i = 2; i <= MAX_BRIEF_REPLACEMENTS_PER_TURN + 1; i++) {
      const rep = store.submitDraft('s1', `call-${i}`, `Revision ${i}: all tests pass.`);
      expect(rep.replayed).toBe(false);
    }
    expect(() => store.submitDraft('s1', 'call-overflow', 'Too many')).toThrow(/At most/);

    // Still waiting on pending approval -> held, not committed yet
    const held = store.onTurnEnded('s1', { phase: 'idle', pendingCount: 1, lastTurnAt: 2000, reply: 'Full markdown reply A' });
    expect(held).toBeNull();
    expect(committed).toHaveLength(0);

    // Pending approval clears -> commits Turn A with Mac A + voiceRequested: true + exact replyDigest!
    const doneA = store.onTurnEnded('s1', { phase: 'idle', pendingCount: 0, lastTurnAt: 2000, reply: 'Full markdown reply A' });
    expect(doneA).not.toBeNull();
    expect(doneA?.text).toBe('Revision 5: all tests pass.');
    expect(doneA?.voiceRequested).toBe(true);
    expect(doneA?.targetDeviceId).toBe('mac-a');
    expect(doneA?.inputClientId).toBe('cid-a');
    expect(doneA?.replyDigest).toBe(computeReplyDigest('Full markdown reply A'));
    expect(committed).toHaveLength(1);

    // Turn B starts immediately and pops queued Prompt B (Mac B, voiceRequested: false)
    store.onTurnStarted('s1', { turnStartedAt: 2010 });
    store.submitDraft('s1', 'call-b1', 'Turn B finished cleanly.');
    const doneB = store.onTurnEnded('s1', { phase: 'idle', pendingCount: 0, lastTurnAt: 3000, reply: 'Reply B' });
    expect(doneB?.targetDeviceId).toBe('mac-b');
    expect(doneB?.voiceRequested).toBe(false);
    expect(doneB?.inputClientId).toBe('cid-b');
    expect(doneB?.replyDigest).toBe(computeReplyDigest('Reply B'));
    expect(committed).toHaveLength(2);
    expect(store.listForSession('s1')).toHaveLength(2);
  });

  it('survives host restart without losing drafts, bindings, or replacement budgets', () => {
    const { db, store, committed, getClock } = makeStore();

    store.noteTurnInput('s-restart', { inputClientId: 'cid-r1', deviceId: 'mac-mbp', voiceRequested: true });
    store.onTurnStarted('s-restart', { turnStartedAt: 5000 });
    for (let i = 1; i <= MAX_BRIEF_REPLACEMENTS_PER_TURN + 1; i++) {
      store.submitDraft('s-restart', `r-call-${i}`, `Draft ${i} before restart.`);
    }

    // Reconstruct a brand-new BriefStore on the same SQLite DB (simulating host restart while runner lives)
    const restarted = new BriefStore({
      db,
      now: () => getClock() + 500,
      onCommitted: (b) => committed.push(b),
    });

    // Duplicate turn-started from catch-up preserves draft & budget
    restarted.onTurnStarted('s-restart', { turnStartedAt: 5000 });

    // Replacement budget is STILL enforced across restart
    expect(() => restarted.submitDraft('s-restart', 'r-call-extra', 'Should fail')).toThrow(/At most/);

    // Replay of existing callKey succeeds idempotently with 0 remaining
    const rep = restarted.submitDraft('s-restart', 'r-call-5', 'ignored');
    expect(rep.replayed).toBe(true);
    expect(rep.replacesRemaining).toBe(0);

    // Clean turn end after restart commits the persisted draft with its original binding
    const done = restarted.onTurnEnded('s-restart', { phase: 'idle', pendingCount: 0, lastTurnAt: 6000, reply: 'Final reply' });
    expect(done).not.toBeNull();
    expect(done?.text).toBe('Draft 5 before restart.');
    expect(done?.targetDeviceId).toBe('mac-mbp');
    expect(done?.voiceRequested).toBe(true);
    expect(committed).toHaveLength(1);
  });

  it('discards drafts on interrupt/error/exit and blocks late tool calls even after fresh queued input', () => {
    const { store, committed } = makeStore();

    // Turn 1 interrupted
    store.noteTurnInput('s2', { inputClientId: 'cid-1', deviceId: 'mac-1', voiceRequested: true });
    store.onTurnStarted('s2', { turnStartedAt: 100 });
    store.submitDraft('s2', 'c-int-1', 'Premature success brief.');
    store.markInterrupted('s2');

    // Fresh input arrives for next turn BEFORE Turn 1 finishes unwinding -> must NOT clear Turn 1's interrupt barrier!
    store.noteTurnInput('s2', { inputClientId: 'cid-2', deviceId: 'mac-2', voiceRequested: true });

    // Late tool call from interrupted Turn 1 is rejected
    expect(() => store.submitDraft('s2', 'c-int-late', 'Late call after interrupt')).toThrow(/interrupted/i);

    // Turn 1 unwinds to idle -> must NOT commit
    expect(store.onTurnEnded('s2', { phase: 'idle', pendingCount: 0, lastTurnAt: 150 })).toBeNull();
    expect(committed).toHaveLength(0);

    // Turn 2 starts fresh -> pops cid-2 / mac-2 cleanly
    store.onTurnStarted('s2', { turnStartedAt: 200 });
    store.submitDraft('s2', 'c-t2', 'Turn 2 succeeded.');
    // Errored turn discards draft
    expect(store.onTurnEnded('s2', { phase: 'idle', error: 'runner crashed', pendingCount: 0, lastTurnAt: 250 })).toBeNull();
    expect(committed).toHaveLength(0);

    // Exited turn discards draft
    store.onTurnStarted('s2', { turnStartedAt: 300 });
    store.submitDraft('s2', 'c-t3', 'Before exit.');
    expect(store.onTurnEnded('s2', { phase: 'exited', pendingCount: 0 })).toBeNull();
    expect(committed).toHaveLength(0);

    // Rollback removes failed send from queue without disturbing active turns
    const rollback = store.noteTurnInput('s2', { inputClientId: 'cid-bad', deviceId: 'mac-x', voiceRequested: true });
    rollback();
    store.onTurnStarted('s2', { turnStartedAt: 400 });
    store.submitDraft('s2', 'c-t4', 'Unbound turn.');
    const done4 = store.onTurnEnded('s2', { phase: 'idle', pendingCount: 0, lastTurnAt: 450, reply: 'Done 4' });
    expect(done4?.targetDeviceId).toBeUndefined();
    expect(done4?.voiceRequested).toBe(false);
  });

  it('deduplicates completed-prompt retries, discards backend-interrupted turns, and reconciles on attach', () => {
    const { db, store, committed, getClock } = makeStore();

    // Prompt A completes cleanly
    store.noteTurnInput('s3', { inputClientId: 'cid-done-a', deviceId: 'mac-a', voiceRequested: true });
    store.onTurnStarted('s3', { turnStartedAt: 1000 });
    store.submitDraft('s3', 'c-a', 'Turn A done.');
    const doneA = store.onTurnEnded('s3', { phase: 'idle', pendingCount: 0, lastTurnAt: 1500, reply: 'Reply A' });
    expect(doneA?.targetDeviceId).toBe('mac-a');
    expect(doneA?.voiceRequested).toBe(true);

    // Retry of completed Prompt A MUST be ignored so Prompt B never inherits A's device/voice flag
    store.noteTurnInput('s3', { inputClientId: 'cid-done-a', deviceId: 'mac-a', voiceRequested: true });
    store.noteTurnInput('s3', { inputClientId: 'cid-b', deviceId: 'mac-b', voiceRequested: false });
    store.onTurnStarted('s3', { turnStartedAt: 2000 });
    store.submitDraft('s3', 'c-b', 'Turn B done.');
    const doneB = store.onTurnEnded('s3', { phase: 'idle', pendingCount: 0, lastTurnAt: 2500, reply: 'Reply B' });
    expect(doneB?.targetDeviceId).toBe('mac-b');
    expect(doneB?.voiceRequested).toBe(false);

    // Backend-interrupted turn-end (e.g. approval-card Cancel) discards draft even without explicit markInterrupted
    store.onTurnStarted('s3', { turnStartedAt: 3000 });
    store.submitDraft('s3', 'c-cancel', 'Should not commit on cancel.');
    expect(
      store.onTurnEnded('s3', { phase: 'idle', pendingCount: 0, lastTurnAt: 3500, reply: 'Cancelled', interrupted: true }),
    ).toBeNull();
    expect(committed).toHaveLength(2);

    // Offline turn completion reconciled cleanly on host restart/attach when lastTurnStartedAt matches
    store.noteTurnInput('s4', { inputClientId: 'cid-off', deviceId: 'mac-mbp', voiceRequested: true });
    store.onTurnStarted('s4', { turnStartedAt: 4000 });
    store.submitDraft('s4', 'c-off-1', 'Finished while host restarted.');
    const restarted = new BriefStore({ db, now: () => getClock() + 1000, onCommitted: (b) => committed.push(b) });
    const recDone = restarted.reconcileOnAttach('s4', {
      phase: 'idle',
      pendingCount: 0,
      lastTurnStartedAt: 4000,
      lastTurnAt: 4500,
      reply: 'Offline final reply',
      interrupted: false,
    });
    expect(recDone?.text).toBe('Finished while host restarted.');
    expect(recDone?.targetDeviceId).toBe('mac-mbp');

    // Offline progression past Turn A (Turn A + Turn B both finished offline) MUST discard stale Turn A draft rather than attaching Turn B's digest
    restarted.noteTurnInput('s4b', { inputClientId: 'cid-a', deviceId: 'mac-a', voiceRequested: true });
    restarted.onTurnStarted('s4b', { turnStartedAt: 4100 });
    restarted.submitDraft('s4b', 'c-4b-a', 'Turn A draft.');
    const restartedMismatch = new BriefStore({ db, now: () => getClock() + 1500, onCommitted: (b) => committed.push(b) });
    expect(
      restartedMismatch.reconcileOnAttach('s4b', {
        phase: 'idle',
        pendingCount: 0,
        lastTurnStartedAt: 4900,
        lastTurnAt: 4950,
        reply: 'Turn B reply',
        interrupted: false,
      }),
    ).toBeNull();

    // Retrying completed initial-session input MUST NOT bind to a later autonomous turn's unbound draft
    restartedMismatch.bindInitialSessionInput('s-init', { inputClientId: 'cid-init-1', deviceId: 'mac-a', voiceRequested: true });
    restartedMismatch.onTurnStarted('s-init', { turnStartedAt: 7000 });
    restartedMismatch.submitDraft('s-init', 'c-init-1', 'Initial turn.');
    restartedMismatch.onTurnEnded('s-init', { phase: 'idle', pendingCount: 0, lastTurnStartedAt: 7000, lastTurnAt: 7100, reply: 'Init' });
    // Later autonomous turn starts unbound
    restartedMismatch.onTurnStarted('s-init', { turnStartedAt: 7200 });
    // Duplicate retry of cid-init-1 arrives -> MUST be ignored!
    restartedMismatch.bindInitialSessionInput('s-init', { inputClientId: 'cid-init-1', deviceId: 'mac-a', voiceRequested: true });
    restartedMismatch.submitDraft('s-init', 'c-init-2', 'Autonomous turn.');
    const autoDone = restartedMismatch.onTurnEnded('s-init', { phase: 'idle', pendingCount: 0, lastTurnStartedAt: 7200, lastTurnAt: 7300, reply: 'Auto' });
    expect(autoDone?.targetDeviceId).toBeUndefined();
    expect(autoDone?.voiceRequested).toBe(false);

    // Offline new turn started while host was down rotates cleanly (does not inherit old turn's draft or budget)
    restarted.onTurnStarted('s5', { turnStartedAt: 5000 });
    for (let i = 1; i <= MAX_BRIEF_REPLACEMENTS_PER_TURN + 1; i++) {
      restarted.submitDraft('s5', `s5-old-${i}`, `Old draft ${i}`);
    }
    const restarted2 = new BriefStore({ db, now: () => getClock() + 2000, onCommitted: (b) => committed.push(b) });
    restarted2.reconcileOnAttach('s5', { phase: 'working', pendingCount: 0, turnStartedAt: 6000 });
    const freshCall = restarted2.submitDraft('s5', 's5-new-1', 'Fresh turn brief.');
    expect(freshCall.replacesRemaining).toBe(MAX_BRIEF_REPLACEMENTS_PER_TURN);

    // Full-reply digest distinguishes replies sharing identical 4,000-char prefix
    const prefix = 'x'.repeat(4100);
    expect(computeReplyDigest(prefix + ' alpha')).not.toBe(computeReplyDigest(prefix + ' beta'));
  });
});
