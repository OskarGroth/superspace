import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it, vi } from 'vitest';
import type { BackendOption, ProfileOption, ProviderQuota, ProviderSegment, QuotaSnapshot } from '../shared/types.ts';
import { MAIN_PROFILE, normalizeProfile, quotaKey } from '../shared/profiles.ts';
import { Db } from '../server/db.ts';
import { listProfiles, loginCommand } from '../server/profiles.ts';
import {
  LIMITED_NO_RESET_TTL_MS,
  NO_RESET_MAX_AGE_MS,
  QUOTA_STALE_AFTER_MS,
  QuotaTracker,
  parseClaudeRateLimit,
  parseCodexRateLimits,
  sqliteQuotaStore,
} from '../server/quota.ts';
import { quotaFor, quotaWatermark, selectEffectiveQuota } from '../web/src/state/quota.ts';
import { rankCarryTargets, selectContinueCandidates } from '../web/src/state/carryTargets.ts';
import { deliverCarryDraft, stashCarryDraft, subscribeCarryDraft, takeCarryDraft } from '../web/src/state/drafts.ts';

describe('Canonical profile normalization & quota edge cases (council findings)', () => {
  it('normalizes main, empty, and single-profile backends identically across server and client', () => {
    expect(normalizeProfile('claude', undefined)).toBeUndefined();
    expect(normalizeProfile('claude', '')).toBeUndefined();
    expect(normalizeProfile('claude', 'main')).toBeUndefined();
    expect(normalizeProfile('claude', 'work')).toBe('work');
    expect(normalizeProfile('codex', 'main')).toBeUndefined();
    expect(normalizeProfile('codex', 'work')).toBe('work');
    expect(normalizeProfile('antigravity', 'work')).toBeUndefined();
    expect(quotaKey('claude', 'main')).toBe('claude:');
    expect(quotaKey('claude', undefined)).toBe('claude:');
    expect(quotaKey('claude', 'work')).toBe('claude:work');
    expect(quotaKey('codex', 'main')).toBe('codex:');
    expect(quotaKey('codex', 'work')).toBe('codex:work');
  });

  it('never rounds 0.4% remaining down to limited (computes status from unrounded capacity)', () => {
    const now = 1_700_000_000_000;
    const codex = parseCodexRateLimits(
      { primary: { usedPercent: 99.6, resetsAt: (now + 3600_000) / 1000, windowDurationMins: 300 } },
      now,
    );
    expect(codex?.status).toBe('warning');
    expect(codex?.remainingPercent).toBe(1);

    const claude = parseClaudeRateLimit(
      { status: 'allowed_warning', utilization: 0.996, resetsAt: (now + 3600_000) / 1000, rateLimitType: 'five_hour' },
      now,
    );
    expect(claude?.status).toBe('warning');
    expect(claude?.remainingPercent).toBe(1);
  });

  it('treats reset-timestamp-only Claude events as unknown rather than ok', () => {
    const now = 1_700_000_000_000;
    const q = parseClaudeRateLimit({ resetsAt: (now + 3600_000) / 1000 }, now);
    expect(q?.status).toBe('unknown');
    expect(q?.remainingPercent).toBeUndefined();
  });

  it('picks the LATEST blocking reset when multiple windows are simultaneously exhausted', () => {
    const now = 1_700_000_000_000;
    const oneHour = now + 3600_000;
    const oneDay = now + 24 * 3600_000;
    const q = parseCodexRateLimits(
      {
        primary: { usedPercent: 100, resetsAt: oneHour / 1000, windowDurationMins: 300 },
        secondary: { usedPercent: 100, resetsAt: oneDay / 1000, windowDurationMins: 10080 },
      },
      now,
    );
    expect(q?.status).toBe('limited');
    expect(q?.resetsAt).toBe(oneDay);
  });

  it('decays old observations cleanly: marks >60m ok/warning stale and expires unreset observations', () => {
    let now = 1_700_000_000_000;
    const tracker = new QuotaTracker({ now: () => now });
    tracker.observe({
      backend: 'claude',
      status: 'ok',
      remainingPercent: 75,
      windows: [{ label: '5h', remainingPercent: 75, status: 'ok', updatedAt: now }],
      updatedAt: now,
      source: 'claude-stream',
    });
    tracker.observe({
      backend: 'codex',
      status: 'limited',
      windows: [{ label: '5h', status: 'limited', updatedAt: now }],
      updatedAt: now,
      source: 'codex-rpc',
    });

    // Lookup with `'main'` matches default Claude entry
    expect(tracker.get('claude', 'main', now)?.remainingPercent).toBe(75);
    expect(tracker.get('claude', 'main', now)?.stale).toBeUndefined();

    // After 65 minutes: ok becomes stale, limited without reset is still active (< 5h)
    now += QUOTA_STALE_AFTER_MS + 5 * 60_000;
    expect(tracker.get('claude', 'main', now)?.stale).toBe(true);
    expect(tracker.get('codex', undefined, now)?.status).toBe('limited');

    // After 5h + 1m: limited without reset expires to unknown (undefined)
    now = 1_700_000_000_000 + LIMITED_NO_RESET_TTL_MS + 60_000;
    expect(tracker.get('codex', undefined, now)).toBeUndefined();

    // After 6h + 1m: unreset ok expires to unknown (undefined)
    now = 1_700_000_000_000 + NO_RESET_MAX_AGE_MS + 60_000;
    expect(tracker.get('claude', 'main', now)).toBeUndefined();
  });
});

describe('SQLite quota persistence & zero write amplification', () => {
  it('persists unexpired observations across restarts, ignores malformed rows, avoids duplicate writes, and supports invalidation', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-quota-db-'));
    const db = new Db(join(dir, 'superspace.db'));
    try {
      const now = 1_700_000_000_000;
      const store = sqliteQuotaStore(db);
      const saveSpy = vi.spyOn(store, 'save');

      // Seed malformed rows (broken JSON AND valid JSON with windows:[null]) — neither may crash startup!
      db.sql
        .prepare(`INSERT INTO quota_observations (backend, profile, data, updated_at, watermark) VALUES ('claude', 'broken', '{not-json', ?, 0)`)
        .run(now);
      db.sql
        .prepare(`INSERT INTO quota_observations (backend, profile, data, updated_at, watermark) VALUES ('codex', '', ?, ?, 0)`)
        .run(JSON.stringify({ backend: 'codex', status: 'ok', windows: [null], updatedAt: now, source: 'codex-rpc' }), now);

      const t1 = new QuotaTracker({ now: () => now, store });
      const obs: ProviderQuota = {
        backend: 'claude',
        profile: 'main', // intentionally passed as 'main' — must normalize to undefined!
        status: 'limited',
        remainingPercent: 0,
        resetsAt: now + 2 * 3600_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: now + 2 * 3600_000, status: 'limited', updatedAt: now }],
        updatedAt: now,
        source: 'claude-stream',
      };
      t1.observe(obs);
      // Observing the exact same snapshot again must NOT amplify writes
      t1.observe(obs);
      expect(saveSpy).toHaveBeenCalledTimes(1);

      // Restart with a brand new QuotaTracker over the same SQLite DB
      const t2 = new QuotaTracker({ now: () => now + 60_000, store: sqliteQuotaStore(db) });
      const restored = t2.get('claude', 'main');
      expect(restored?.status).toBe('limited');
      expect(restored?.profile).toBeUndefined();

      // Older replayed log must NOT overwrite the newer persisted row
      t2.observe({
        backend: 'claude',
        status: 'ok',
        remainingPercent: 90,
        windows: [{ label: '5h', remainingPercent: 90, resetsAt: now + 2 * 3600_000, status: 'ok', updatedAt: now - 30_000 }],
        updatedAt: now - 30_000,
        source: 'claude-stream',
      });
      expect(t2.get('claude', undefined)?.status).toBe('limited');

      // Explicit invalidation (e.g. re-login) removes visible quota AND persists a cutoff watermark
      // so unchanged older live runner observations cannot re-inject old limits!
      t2.invalidate('claude', 'main', now + 60_000);
      expect(t2.get('claude', undefined)).toBeUndefined();
      t2.observe(obs); // stale pre-invalidation observation must be rejected!
      expect(t2.get('claude', undefined)).toBeUndefined();

      // Watermark survives restart AND blocks client direct `live.quota` fallback via selectEffectiveQuota
      const t3 = new QuotaTracker({ now: () => now + 120_000, store: sqliteQuotaStore(db) });
      t3.observe(obs);
      expect(t3.get('claude', undefined)).toBeUndefined();
      const snap3 = t3.snapshot(now + 120_000);
      const wm = quotaWatermark(snap3, 'claude', 'main');
      expect(wm).toBeGreaterThanOrEqual(now + 60_000);
      expect(selectEffectiveQuota(obs, undefined, now + 120_000, wm)).toBeUndefined();

      // Expiry retains watermark so replayed older `90% left` cannot resurrect after a newer limit expires!
      let clock = now + 200_000;
      const t4 = new QuotaTracker({ now: () => clock, store: sqliteQuotaStore(db) });
      t4.observe({
        backend: 'antigravity',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: clock + 60_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: clock + 60_000, status: 'limited', updatedAt: clock }],
        updatedAt: clock,
        source: 'agy-cli',
      });
      clock += 120_000; // Limit has now expired
      expect(t4.get('antigravity', undefined, clock)).toBeUndefined();
      // Replay an OLDER 90% observation from before the expired limit — watermark must block resurrection!
      t4.observe({
        backend: 'antigravity',
        status: 'ok',
        remainingPercent: 90,
        windows: [{ label: '5h', remainingPercent: 90, resetsAt: clock + 3600_000, status: 'ok', updatedAt: clock - 150_000 }],
        updatedAt: clock - 150_000,
        source: 'agy-cli',
      });
      expect(t4.get('antigravity', undefined, clock)).toBeUndefined();

      // Even if get()/snapshot() was NEVER called after expiry, observe() must expire the old entry
      // and advance the watermark before evaluating an older replay!
      let clock2 = now + 500_000;
      const t5 = new QuotaTracker({ now: () => clock2, store: sqliteQuotaStore(db) });
      t5.observe({
        backend: 'codex',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: clock2 + 60_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: clock2 + 60_000, status: 'limited', updatedAt: clock2 }],
        updatedAt: clock2,
        source: 'codex-rpc',
      });
      clock2 += 120_000; // Expired, WITHOUT calling get() or snapshot()
      t5.observe({
        backend: 'codex',
        status: 'ok',
        remainingPercent: 85,
        windows: [{ label: '5h', remainingPercent: 85, resetsAt: clock2 + 3600_000, status: 'ok', updatedAt: clock2 - 150_000 }],
        updatedAt: clock2 - 150_000,
        source: 'codex-rpc',
      });
      expect(t5.get('codex', undefined, clock2)).toBeUndefined();

      // Per-window watermark filtering: after invalidation at `cut`, a mixed multi-window payload
      // carrying a fresh 5h window alongside a retained pre-invalidation 7d limited window must drop
      // the pre-invalidation 7d window on both server AND client!
      const cut = clock2 + 10_000;
      t5.invalidate('claude', 'work', cut);
      const mixedPayload: ProviderQuota = {
        backend: 'claude',
        profile: 'work',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: cut + 4 * 86_400_000,
        windows: [
          { label: '5h', remainingPercent: 92, resetsAt: cut + 5 * 3600_000, status: 'ok', updatedAt: cut + 5_000 },
          { label: '7d', remainingPercent: 0, resetsAt: cut + 4 * 86_400_000, status: 'limited', updatedAt: cut - 20_000 },
        ],
        updatedAt: cut + 5_000,
        source: 'claude-stream',
      };
      t5.observe(mixedPayload);
      const afterMixed = t5.get('claude', 'work', cut + 5_000);
      expect(afterMixed?.status).toBe('ok');
      expect(afterMixed?.remainingPercent).toBe(92);
      expect(afterMixed?.windows.map((w) => w.label)).toEqual(['5h']);

      const clientFiltered = selectEffectiveQuota(mixedPayload, undefined, cut + 5_000, cut);
      expect(clientFiltered?.status).toBe('ok');
      expect(clientFiltered?.remainingPercent).toBe(92);
      expect(clientFiltered?.windows.map((w) => w.label)).toEqual(['5h']);

      // Cross-window isolation: an active 7d limit resetting tomorrow MUST NOT be erased
      // when another session emits a newer, already-expired 5h observation.
      const t6Now = cut + 100_000;
      const t6 = new QuotaTracker({ now: () => t6Now, store: sqliteQuotaStore(db) });
      t6.observe({
        backend: 'claude',
        profile: 'team',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t6Now + 24 * 3600_000,
        windows: [{ label: '7d', remainingPercent: 0, resetsAt: t6Now + 24 * 3600_000, status: 'limited', updatedAt: t6Now - 10_000 }],
        updatedAt: t6Now - 10_000,
        source: 'claude-stream',
      });
      // Incoming newer observation whose ONLY window (5h) already reset 1 second ago:
      t6.observe({
        backend: 'claude',
        profile: 'team',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t6Now - 1_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: t6Now - 1_000, status: 'limited', updatedAt: t6Now }],
        updatedAt: t6Now,
        source: 'claude-stream',
      });
      const preserved = t6.get('claude', 'team', t6Now);
      expect(preserved?.status).toBe('limited');
      expect(preserved?.windows.map((w) => w.label)).toEqual(['7d']);
      expect(preserved?.resetsAt).toBe(t6Now + 24 * 3600_000);

      // Partial supersession + replay + restart:
      // 1. Observe active 7d ok AND 5h limited
      // 2. Observe newer, already-expired 5h -> drops 5h while keeping 7d ok AND persisting per-label 5h cutoff
      // 3. Replay older 5h limited both in-memory AND after restarting QuotaTracker -> stays 7d ok!
      // 4. Observe a genuinely newer 5h after the cutoff -> accepted cleanly!
      const t7Now = t6Now + 100_000;
      const t7 = new QuotaTracker({ now: () => t7Now, store: sqliteQuotaStore(db) });
      const oldFiveH: ProviderQuota = {
        backend: 'claude',
        profile: 'partial',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t7Now + 60_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: t7Now + 60_000, status: 'limited', updatedAt: t7Now - 20_000 }],
        updatedAt: t7Now - 20_000,
        source: 'claude-stream',
      };
      t7.observe({
        backend: 'claude',
        profile: 'partial',
        status: 'ok',
        remainingPercent: 80,
        resetsAt: t7Now + 5 * 86_400_000,
        windows: [{ label: '7d', remainingPercent: 80, resetsAt: t7Now + 5 * 86_400_000, status: 'ok', updatedAt: t7Now - 20_000 }],
        updatedAt: t7Now - 20_000,
        source: 'claude-stream',
      });
      t7.observe(oldFiveH);
      expect(t7.get('claude', 'partial', t7Now)?.status).toBe('limited');
      // Newer already-expired 5h supersedes old 5h without wiping 7d:
      t7.observe({
        backend: 'claude',
        profile: 'partial',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t7Now - 1_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: t7Now - 1_000, status: 'limited', updatedAt: t7Now }],
        updatedAt: t7Now,
        source: 'claude-stream',
      });
      expect(t7.get('claude', 'partial', t7Now)?.status).toBe('ok');
      expect(t7.get('claude', 'partial', t7Now)?.windows.map((w) => w.label)).toEqual(['7d']);
      // Replay older 5h in-memory -> blocked by per-label cutoff:
      t7.observe(oldFiveH);
      expect(t7.get('claude', 'partial', t7Now)?.status).toBe('ok');
      expect(t7.get('claude', 'partial', t7Now)?.windows.map((w) => w.label)).toEqual(['7d']);
      // Restart over the same SQLite DB -> replay older 5h STILL blocked, while 7d survives:
      const t7Restart = new QuotaTracker({ now: () => t7Now + 5_000, store: sqliteQuotaStore(db) });
      t7Restart.observe(oldFiveH);
      expect(t7Restart.get('claude', 'partial', t7Now + 5_000)?.status).toBe('ok');
      expect(t7Restart.get('claude', 'partial', t7Now + 5_000)?.windows.map((w) => w.label)).toEqual(['7d']);
      // Genuinely newer 5h after the cutoff is accepted:
      t7Restart.observe({
        backend: 'claude',
        profile: 'partial',
        status: 'ok',
        remainingPercent: 95,
        resetsAt: t7Now + 5 * 3600_000,
        windows: [{ label: '5h', remainingPercent: 95, resetsAt: t7Now + 5 * 3600_000, status: 'ok', updatedAt: t7Now + 5_000 }],
        updatedAt: t7Now + 5_000,
        source: 'claude-stream',
      });
      expect(t7Restart.get('claude', 'partial', t7Now + 5_000)?.windows.map((w) => w.label).sort()).toEqual(['5h', '7d']);

      // Mixed incoming payload (newer expired 5h alongside active 7d) drops an existing older 5h limit immediately:
      const t8Now = t7Now + 100_000;
      const t8 = new QuotaTracker({ now: () => t8Now, store: sqliteQuotaStore(db) });
      t8.observe({
        backend: 'claude',
        profile: 'mixed-exp',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t8Now + 60_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: t8Now + 60_000, status: 'limited', updatedAt: t8Now - 20_000 }],
        updatedAt: t8Now - 20_000,
        source: 'claude-stream',
      });
      t8.observe({
        backend: 'claude',
        profile: 'mixed-exp',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: t8Now + 5 * 86_400_000,
        windows: [
          { label: '5h', remainingPercent: 0, resetsAt: t8Now - 1_000, status: 'limited', updatedAt: t8Now },
          { label: '7d', remainingPercent: 88, resetsAt: t8Now + 5 * 86_400_000, status: 'ok', updatedAt: t8Now },
        ],
        updatedAt: t8Now,
        source: 'claude-stream',
      });
      expect(t8.get('claude', 'mixed-exp', t8Now)?.status).toBe('ok');
      expect(t8.get('claude', 'mixed-exp', t8Now)?.windows.map((w) => w.label)).toEqual(['7d']);

      // snapshot() partial expiry preserves existing per-label window_watermarks across restart:
      let snapClock = t8Now + 100_000;
      const t9 = new QuotaTracker({ now: () => snapClock, store: sqliteQuotaStore(db) });
      const old5hSnap: ProviderQuota = {
        backend: 'claude',
        profile: 'snap-wm',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: snapClock + 60_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: snapClock + 60_000, status: 'limited', updatedAt: snapClock - 10_000 }],
        updatedAt: snapClock - 10_000,
        source: 'claude-stream',
      };
      t9.observe({
        backend: 'claude',
        profile: 'snap-wm',
        status: 'ok',
        remainingPercent: 70,
        resetsAt: snapClock + 5 * 86_400_000,
        windows: [
          { label: '7d', remainingPercent: 70, resetsAt: snapClock + 5 * 86_400_000, status: 'ok', updatedAt: snapClock - 10_000 },
          { label: 'Overage', remainingPercent: 50, resetsAt: snapClock + 30_000, status: 'ok', updatedAt: snapClock - 10_000 },
        ],
        updatedAt: snapClock - 10_000,
        source: 'claude-stream',
      });
      t9.observe(old5hSnap);
      // Supersede 5h with a newer expired 5h -> persists per-label 5h cutoff:
      t9.observe({
        backend: 'claude',
        profile: 'snap-wm',
        status: 'limited',
        remainingPercent: 0,
        resetsAt: snapClock - 1_000,
        windows: [{ label: '5h', remainingPercent: 0, resetsAt: snapClock - 1_000, status: 'limited', updatedAt: snapClock }],
        updatedAt: snapClock,
        source: 'claude-stream',
      });
      // Advance clock so Overage expires during snapshot() (while 7d stays alive):
      snapClock += 40_000;
      t9.snapshot(snapClock);
      // Restart and replay old 5h limit -> MUST still be blocked!
      const t9Restart = new QuotaTracker({ now: () => snapClock, store: sqliteQuotaStore(db) });
      t9Restart.observe(old5hSnap);
      expect(t9Restart.get('claude', 'snap-wm', snapClock)?.status).toBe('ok');
      expect(t9Restart.get('claude', 'snap-wm', snapClock)?.windows.map((w) => w.label)).toEqual(['7d']);
    } finally {
      db.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe('Claude profile isolation & login command quoting', () => {
  it('ignores symlinked profile directories and quotes paths with spaces in loginCommand', () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-prof-sec-'));
    const realTarget = join(dir, 'outside');
    const profilesDir = join(dir, 'profiles dir');
    mkdirSync(realTarget, { recursive: true });
    mkdirSync(join(profilesDir, 'work'), { recursive: true });
    symlinkSync(realTarget, join(profilesDir, 'sneaky'));

    const prev = process.env.SUPERSPACE_PROFILES_DIR;
    process.env.SUPERSPACE_PROFILES_DIR = profilesDir;
    try {
      const names = listProfiles().map((p) => p.name);
      expect(names).toContain('main');
      expect(names).toContain('work');
      expect(names).not.toContain('sneaky');

      const cmd = loginCommand({ name: 'work', dir: join(profilesDir, 'work') });
      expect(cmd).toContain("CLAUDE_CONFIG_DIR='");
      expect(cmd).not.toContain("'~/");
      expect(cmd).toContain('claude auth login --claudeai');
    } finally {
      if (prev === undefined) delete process.env.SUPERSPACE_PROFILES_DIR;
      else process.env.SUPERSPACE_PROFILES_DIR = prev;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe('Headroom target ranking, ContinueElsewhere selection & draft carry-over', () => {
  const now = 1_700_000_000_000;
  const backends: BackendOption[] = [
    { id: 'claude', label: 'Claude Code', ready: true, models: [] },
    { id: 'codex', label: 'Codex', ready: true, models: [] },
    { id: 'antigravity', label: 'Antigravity', ready: true, models: [] },
  ];
  const profiles: ProfileOption[] = [
    { name: MAIN_PROFILE, ready: true },
    { name: 'work', ready: true },
  ];

  it('ranks ok > unknown/stale > warning > limited > unready, preferring segment reuse within tier', () => {
    const snapshot: QuotaSnapshot = {
      updatedAt: now,
      providers: [
        {
          backend: 'claude',
          profile: 'work',
          status: 'limited',
          remainingPercent: 0,
          resetsAt: now + 2 * 3600_000,
          windows: [{ label: '5h', remainingPercent: 0, resetsAt: now + 2 * 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'claude-stream',
        },
        {
          backend: 'codex',
          status: 'ok',
          remainingPercent: 60,
          windows: [{ label: '5h', remainingPercent: 60, resetsAt: now + 4 * 3600_000, status: 'ok' }],
          updatedAt: now,
          source: 'codex-rpc',
        },
        {
          backend: 'antigravity',
          status: 'ok',
          remainingPercent: 90,
          windows: [{ label: '5h', remainingPercent: 90, resetsAt: now + 4 * 3600_000, status: 'ok' }],
          updatedAt: now,
          source: 'agy-cli',
        },
      ],
    };

    const segments: ProviderSegment[] = [
      { seq: 0, threadId: 't1', sessionId: 's0', backend: 'claude', handoffMode: 'initial', startedAt: 1, lastSeenAt: 1, lastSeenEntryCount: 2 },
      { seq: 1, threadId: 't1', sessionId: 's1', backend: 'codex', handoffMode: 'full_brief', startedAt: 2, lastSeenAt: 2, lastSeenEntryCount: 2 },
    ];

    // Matches `'main'` cleanly on client quotaFor
    expect(quotaFor(snapshot, 'claude', 'work', now)?.status).toBe('limited');

    const ranked = rankCarryTargets({
      backends,
      profiles,
      snapshot,
      segments,
      excludeBackend: 'claude',
      excludeProfile: 'main',
      now,
    });

    // Both codex (60%, reusesSegment=true) and antigravity (90%, reusesSegment=false) are tier 0;
    // segment continuity puts codex first, antigravity second, limited claude:work last!
    expect(ranked.map((r) => r.key)).toEqual(['codex:', 'antigravity:', 'claude:work']);
    expect(ranked[2]!.tier).toBe(3);

    const cont = selectContinueCandidates(ranked, undefined, 'limit');
    expect(cont.allLimited).toBe(false);
    expect(cont.eligible.map((e) => e.key)).toEqual(['codex:', 'antigravity:']);
  });

  it('reports allLimited with earliest reset when every alternative target is limited', () => {
    const snapshot: QuotaSnapshot = {
      updatedAt: now,
      providers: [
        {
          backend: 'claude',
          profile: 'work',
          status: 'limited',
          resetsAt: now + 3 * 3600_000,
          windows: [{ label: '5h', resetsAt: now + 3 * 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'claude-stream',
        },
        {
          backend: 'codex',
          status: 'limited',
          resetsAt: now + 3600_000,
          windows: [{ label: '5h', resetsAt: now + 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'codex-rpc',
        },
        {
          backend: 'antigravity',
          status: 'limited',
          resetsAt: now + 5 * 3600_000,
          windows: [{ label: '5h', resetsAt: now + 5 * 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'agy-cli',
        },
      ],
    };

    const ranked = rankCarryTargets({
      backends,
      profiles,
      snapshot,
      excludeBackend: 'claude',
      excludeProfile: 'main',
      now,
    });
    const cont = selectContinueCandidates(ranked, undefined, 'limit');
    expect(cont.allLimited).toBe(true);
    expect(cont.eligible).toHaveLength(0);
    expect(cont.earliestReset?.key).toBe('codex:');
  });

  it('picks the true earliest reset across all limited targets even when a later-resetting provider has a reused segment', () => {
    const snapshot: QuotaSnapshot = {
      updatedAt: now,
      providers: [
        {
          backend: 'codex',
          status: 'limited',
          resetsAt: now + 5 * 3600_000,
          windows: [{ label: '5h', resetsAt: now + 5 * 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'codex-rpc',
        },
        {
          backend: 'antigravity',
          status: 'limited',
          resetsAt: now + 3600_000,
          windows: [{ label: '5h', resetsAt: now + 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'agy-cli',
        },
      ],
    };
    const segments: ProviderSegment[] = [
      { seq: 0, threadId: 't1', sessionId: 's0', backend: 'claude', handoffMode: 'initial', startedAt: 1, lastSeenAt: 1, lastSeenEntryCount: 2 },
      { seq: 1, threadId: 't1', sessionId: 's1', backend: 'codex', handoffMode: 'full_brief', startedAt: 2, lastSeenAt: 2, lastSeenEntryCount: 2 },
    ];
    const ranked = rankCarryTargets({
      backends,
      profiles: [{ name: MAIN_PROFILE, ready: true }],
      snapshot,
      segments,
      excludeBackend: 'claude',
      excludeProfile: 'main',
      now,
    });
    // Codex ranks first due to segment continuity, but Antigravity resets sooner (1h vs 5h).
    expect(ranked[0]!.key).toBe('codex:');
    const cont = selectContinueCandidates(ranked, undefined, 'limit');
    expect(cont.allLimited).toBe(true);
    expect(cont.earliestReset?.key).toBe('antigravity:');
  });

  it('does not claim allLimited when a warning target exists alongside a limited target', () => {
    const snapshot: QuotaSnapshot = {
      updatedAt: now,
      providers: [
        {
          backend: 'codex',
          status: 'warning',
          remainingPercent: 12,
          resetsAt: now + 3600_000,
          windows: [{ label: '5h', remainingPercent: 12, resetsAt: now + 3600_000, status: 'warning' }],
          updatedAt: now,
          source: 'codex-rpc',
        },
        {
          backend: 'antigravity',
          status: 'limited',
          resetsAt: now + 2 * 3600_000,
          windows: [{ label: '5h', resetsAt: now + 2 * 3600_000, status: 'limited' }],
          updatedAt: now,
          source: 'agy-cli',
        },
      ],
    };
    const ranked = rankCarryTargets({
      backends,
      profiles: [{ name: MAIN_PROFILE, ready: true }],
      snapshot,
      excludeBackend: 'claude',
      excludeProfile: 'main',
      now,
    });
    const cont = selectContinueCandidates(ranked, undefined, 'limit');
    expect(cont.allLimited).toBe(false);
    expect(cont.eligible).toHaveLength(0);
  });

  it('transfers unsent composer text + attachments once via stashCarryDraft/takeCarryDraft without overwriting an occupied pending slot', () => {
    expect(
      deliverCarryDraft('target-1', {
        text: 'Finish the migration',
        attachments: [{ name: 'spec.txt', type: 'text/plain', data: 'aGVsbG8=' }],
      }),
    ).toBe(true);
    // A second carry to the same still-unmounted target must be rejected so the first pending draft is never lost.
    expect(
      deliverCarryDraft('target-1', {
        text: 'Do not overwrite',
        attachments: [],
      }),
    ).toBe(false);
    expect(takeCarryDraft('target-1')).toEqual({
      text: 'Finish the migration',
      attachments: [{ name: 'spec.txt', type: 'text/plain', data: 'aGVsbG8=' }],
    });
    expect(takeCarryDraft('target-1')).toBeUndefined();
    // Stashing again after consumption succeeds cleanly.
    stashCarryDraft('target-1', { text: 'Fresh draft', attachments: [] });
    expect(takeCarryDraft('target-1')?.text).toBe('Fresh draft');
  });

  it('delivers carried drafts live to an already-mounted empty target and refuses to overwrite a non-empty target', () => {
    let targetDraft = '';
    const unsub = subscribeCarryDraft('mounted-1', (draft) => {
      if (targetDraft.trim().length > 0) return false;
      targetDraft = draft.text;
      return true;
    });
    try {
      expect(deliverCarryDraft('mounted-1', { text: 'Carry me', attachments: [] })).toBe(true);
      expect(targetDraft).toBe('Carry me');
      // Target is now non-empty — delivering again must return false (caller keeps source draft) and leave stash empty
      expect(deliverCarryDraft('mounted-1', { text: 'Second draft', attachments: [] })).toBe(false);
      expect(targetDraft).toBe('Carry me');
      expect(takeCarryDraft('mounted-1')).toBeUndefined();
    } finally {
      unsub();
    }
  });

  it('keeps threadSwitch.css contrast guardrails intact (no sub-4.5:1 opacity dimming or muted selected rows)', () => {
    const css = readFileSync(join(process.cwd(), 'web/src/threadSwitch.css'), 'utf8');
    expect(css).not.toMatch(/\.ts-backend-opt\.unready\s*\{[^}]*opacity\s*:/s);
    expect(css).toMatch(/\.ts-backend-opt\.selected\s+\.ts-headroom[\s\S]*?color:\s*var\(--text\)/);
    expect(css).toMatch(/\.ts-backend-opt\.selected\.limited\s+\.ts-backend-label[\s\S]*?color:\s*var\(--text\)/);
  });
});
