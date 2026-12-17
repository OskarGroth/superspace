import { afterAll, describe, expect, it } from 'vitest';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_AGY_TTL_MS,
  expireStaleQuota,
  mergeProviderQuota,
  parseAgyUsageJson,
  parseClaudeRateLimit,
  parseCodexRateLimits,
  QuotaTracker,
} from '../server/quota.ts';
import { checkAgyAuth, readAgyUsage } from '../server/acp.ts';
import { initialState, publicState, reduce } from '../server/streamState.ts';
import { CODEX_RATE_LIMITS_META, codexInitialState, codexReduce } from '../server/codexState.ts';
import { formatResetIn, mostUrgentQuota, primaryQuotaPace, quotaProviderName, selectEffectiveQuota } from '../web/src/state/quota.ts';
import { preferredReadyProfile, rankCarryTargets, supportsNamedProfiles } from '../web/src/state/carryTargets.ts';

const tmpRoot = mkdtempSync(join(tmpdir(), 'ss-quota-'));
afterAll(() => rmSync(tmpRoot, { recursive: true, force: true }));

const NOW = Date.parse('2026-12-04T22:00:00Z');

describe('parseClaudeRateLimit', () => {
  it('handles 0..1 fraction, epoch seconds vs ms, and rateLimitType labels', () => {
    const resetsSec = Math.floor((NOW + 2 * 3600_000) / 1000);
    const q = parseClaudeRateLimit(
      { status: 'allowed', utilization: 0.72, resetsAt: resetsSec, rateLimitType: 'five_hour' },
      NOW,
      'work',
    );
    const resetsMs = resetsSec * 1000;
    const win5hStart = resetsMs - 300 * 60_000;
    const elapsed5h = (NOW - win5hStart) / (300 * 60_000);
    expect(q).toEqual({
      backend: 'claude',
      profile: 'work',
      status: 'ok',
      remainingPercent: 28,
      resetsAt: resetsMs,
      windows: [
        {
          label: '5h',
          remainingPercent: 28,
          resetsAt: resetsMs,
          windowDurationMins: 300,
          updatedAt: NOW,
          tone: 'green',
          pace: {
            elapsedFraction: elapsed5h,
            projectedPercent: 72 / elapsed5h,
            runsOutAt: Math.round(win5hStart + (NOW - win5hStart) * (100 / 72)),
            paceLabel: 'At this rate, hits limit before reset',
          },
          status: 'ok',
        },
      ],
      updatedAt: NOW,
      source: 'claude-stream',
    });

    const resets3dMs = NOW + 3 * 86_400_000;
    const opus = parseClaudeRateLimit(
      { status: 'allowed', utilization: 0.4, resetsAt: resets3dMs, rateLimitType: 'seven_day_opus' },
      NOW,
    );
    expect(opus?.windows[0]?.label).toBe('7d Opus');
    expect(opus?.resetsAt).toBe(resets3dMs);

    const sonnet = parseClaudeRateLimit(
      { status: 'allowed', utilization: 0, resetsAt: resets3dMs, rateLimitType: 'seven_day_sonnet' },
      NOW,
    );
    expect(sonnet?.windows[0]?.label).toBe('7d Sonnet');
    expect(sonnet?.remainingPercent).toBe(100);
  });

  it('handles 1 < u <= 100 percentage defensively and clamps to [0, 100]', () => {
    const warn = parseClaudeRateLimit({ status: 'allowed', utilization: 85, rateLimitType: 'seven_day' }, NOW);
    expect(warn?.remainingPercent).toBe(15);
    expect(warn?.status).toBe('warning');
    expect(warn?.windows[0]?.label).toBe('7d');

    const over = parseClaudeRateLimit({ status: 'rejected', utilization: 120, rateLimitType: 'five_hour' }, NOW);
    expect(over?.remainingPercent).toBe(0);
    expect(over?.status).toBe('limited');
  });

  it('maps allowed_warning and rejected statuses, and keeps missing utilization undefined (never 0)', () => {
    const warn = parseClaudeRateLimit({ status: 'allowed_warning', rateLimitType: 'five_hour' }, NOW);
    expect(warn?.status).toBe('warning');
    expect(warn?.remainingPercent).toBeUndefined();
    expect(warn?.windows[0]?.remainingPercent).toBeUndefined();

    const rejected = parseClaudeRateLimit({ status: 'rejected', resetsAt: Math.floor((NOW + 60_000) / 1000) }, NOW);
    expect(rejected?.status).toBe('limited');
    expect(rejected?.remainingPercent).toBeUndefined();

    expect(parseClaudeRateLimit({}, NOW)).toBeUndefined();
    expect(parseClaudeRateLimit(null, NOW)).toBeUndefined();
  });
});

describe('parseCodexRateLimits', () => {
  it('parses account/rateLimits/read payload with primary & secondary windows', () => {
    const reset5h = Math.floor((NOW + 3 * 3600_000) / 1000);
    const reset7d = Math.floor((NOW + 5 * 86_400_000) / 1000);
    const q = parseCodexRateLimits(
      {
        ordinaryUsageAllowed: true,
        rateLimits: {
          primary: { usedPercent: 18, windowDurationMins: 300, resetsAt: reset5h },
          secondary: { usedPercent: 84, windowDurationMins: 10080, resetsAt: reset7d },
        },
      },
      NOW,
    );
    expect(q).toBeDefined();
    expect(q?.backend).toBe('codex');
    expect(q?.source).toBe('codex-rpc');
    expect(q?.status).toBe('warning');
    expect(q?.remainingPercent).toBe(16);
    expect(q?.resetsAt).toBe(reset7d * 1000);
    const reset5hMs = reset5h * 1000;
    const reset7dMs = reset7d * 1000;
    const start5h = reset5hMs - 300 * 60_000;
    const start7d = reset7dMs - 10080 * 60_000;
    const elapsed5h = (NOW - start5h) / (300 * 60_000);
    const elapsed7d = (NOW - start7d) / (10080 * 60_000);
    expect(q?.windows).toEqual([
      {
        label: '5h',
        remainingPercent: 82,
        resetsAt: reset5hMs,
        windowDurationMins: 300,
        tone: 'green',
        pace: {
          elapsedFraction: elapsed5h,
          projectedPercent: 18 / elapsed5h,
          paceLabel: `On pace for ~${Math.round(18 / elapsed5h)}% at reset`,
        },
        status: 'ok',
      },
      {
        label: '7d',
        remainingPercent: 16,
        resetsAt: reset7dMs,
        windowDurationMins: 10080,
        tone: 'green',
        pace: {
          elapsedFraction: elapsed7d,
          projectedPercent: 84 / elapsed7d,
          runsOutAt: Math.round(start7d + (NOW - start7d) * (100 / 84)),
          paceLabel: 'At this rate, hits limit before reset',
        },
        status: 'warning',
      },
    ]);
  });

  it('parses account/rateLimits/updated direct or snake_case snapshots and ordinaryUsageAllowed: false', () => {
    const resetMs = NOW + 1800_000;
    const direct = parseCodexRateLimits(
      {
        primary: { used_percent: 35, window_duration_mins: 300, resets_at: resetMs },
      },
      NOW,
    );
    expect(direct?.status).toBe('ok');
    expect(direct?.remainingPercent).toBe(65);
    expect(direct?.resetsAt).toBe(resetMs);

    const blocked = parseCodexRateLimits(
      {
        ordinaryUsageAllowed: false,
        rateLimits: {
          primary: { usedPercent: 50, windowDurationMins: 300, resetsAt: resetMs },
        },
      },
      NOW,
    );
    expect(blocked?.status).toBe('limited');
    expect(blocked?.windows[0]?.status).toBe('limited');
  });
});

describe('parseAgyUsageJson', () => {
  it('parses realistic agy usage --json output including epoch-0 untouched buckets', () => {
    const stdout = JSON.stringify({
      status: 'SUCCESS',
      command: {
        name: 'usage',
        data: {
          groups: [
            {
              name: 'Gemini Models',
              buckets: [
                {
                  id: 'gemini-weekly',
                  name: 'Weekly Limit Remaining',
                  window: 'weekly',
                  remaining_fraction: 0.8871,
                  reset_time: '2026-12-08T10:42:08Z',
                },
                {
                  id: 'gemini-5h',
                  name: 'Five Hour Limit Remaining',
                  window: '5h',
                  remaining_fraction: 0.18,
                  reset_time: '2026-12-05T02:50:30Z',
                },
              ],
            },
            {
              name: 'Claude and GPT models',
              buckets: [
                {
                  id: '3p-weekly',
                  name: 'Weekly Limit Remaining',
                  window: 'weekly',
                  remaining_fraction: 1,
                  reset_time: '1970-01-01T00:00:00Z',
                },
              ],
            },
          ],
        },
      },
    });

    const q = parseAgyUsageJson(stdout, NOW);
    expect(q).toBeDefined();
    expect(q?.backend).toBe('antigravity');
    expect(q?.source).toBe('agy-cli');
    expect(q?.status).toBe('warning');
    expect(q?.remainingPercent).toBe(18);
    expect(q?.resetsAt).toBe(Date.parse('2026-12-05T02:50:30Z'));
    expect(q?.windows.map((w) => ({ label: w.label, rem: w.remainingPercent, resetsAt: w.resetsAt }))).toEqual([
      { label: 'Gemini 7d', rem: 89, resetsAt: Date.parse('2026-12-08T10:42:08Z') },
      { label: 'Gemini 5h', rem: 18, resetsAt: Date.parse('2026-12-05T02:50:30Z') },
      { label: 'Claude/GPT 7d', rem: 100, resetsAt: undefined },
    ]);
  });

  it('supports top-level groups[] and rejects non-JSON output cleanly', () => {
    const q = parseAgyUsageJson(
      JSON.stringify({
        groups: [{ name: 'Gemini Models', buckets: [{ window: '5h', remaining_fraction: 0, reset_time: '2026-12-05T01:00:00Z' }] }],
      }),
      NOW,
    );
    expect(q?.status).toBe('limited');
    expect(q?.remainingPercent).toBe(0);
    expect(parseAgyUsageJson('Gemini Models\tWeekly Limit Remaining\t100%\t2099-01-01T00:00:00Z')).toBeUndefined();
  });
});

describe('readAgyUsage CLI fallback', () => {
  it('reads JSON quota when supported and falls back to plain `agy usage` on unknown-flag errors', async () => {
    const jsonBin = join(tmpRoot, 'agy-json.mjs');
    writeFileSync(
      jsonBin,
      `#!/usr/bin/env node
if (process.argv.includes('--json')) {
  process.stdout.write(JSON.stringify({ command: { data: { groups: [{ name: 'Gemini Models', buckets: [{ window: '5h', remaining_fraction: 0.75, reset_time: '2099-01-01T00:00:00Z' }] }] } } }));
  process.exit(0);
}
process.stdout.write('Gemini Models\\t5h\\t75%\\n');
`,
    );
    chmodSync(jsonBin, 0o755);

    const res = await readAgyUsage(jsonBin);
    expect(res.auth).toEqual({ ok: true });
    expect(res.quota?.remainingPercent).toBe(75);

    const legacyBin = join(tmpRoot, 'agy-legacy.mjs');
    writeFileSync(
      legacyBin,
      `#!/usr/bin/env node
if (process.argv.includes('--json')) {
  process.stderr.write('error: unknown flag --json\\n');
  process.exit(2);
}
process.stdout.write('Gemini Models\\tWeekly Limit Remaining\\t100%\\t2099-01-01T00:00:00Z\\n');
`,
    );
    chmodSync(legacyBin, 0o755);

    const fallback = await readAgyUsage(legacyBin);
    expect(fallback.auth).toEqual({ ok: true });
    expect(fallback.quota).toBeUndefined();
    expect(await checkAgyAuth(legacyBin)).toEqual({ ok: true });
  });
});

describe('expireStaleQuota & QuotaTracker', () => {
  it('expires windows past resetsAt and automatically clears stale warnings/limits', () => {
    const q = parseCodexRateLimits(
      {
        rateLimits: {
          primary: { usedPercent: 95, windowDurationMins: 300, resetsAt: NOW + 1000 },
          secondary: { usedPercent: 30, windowDurationMins: 10080, resetsAt: NOW + 86_400_000 },
        },
      },
      NOW,
    )!;
    expect(q.status).toBe('warning');

    // After primary resets, only secondary remains -> back to ok!
    const afterPrimary = expireStaleQuota(q, NOW + 2000);
    expect(afterPrimary?.status).toBe('ok');
    expect(afterPrimary?.remainingPercent).toBe(70);
    expect(afterPrimary?.windows).toHaveLength(1);

    // After secondary also resets -> completely cleared.
    expect(expireStaleQuota(q, NOW + 86_400_001)).toBeUndefined();
  });

  it('caches Antigravity reads for 60s, sorts canonically, and evicts expired entries in snapshot()', async () => {
    let clock = NOW;
    const tracker = new QuotaTracker({ agyTtlMs: DEFAULT_AGY_TTL_MS, now: () => clock });

    let calls = 0;
    const readAgy = async () => {
      calls++;
      return parseAgyUsageJson(
        JSON.stringify({
          groups: [{ name: 'Gemini Models', buckets: [{ window: '5h', remaining_fraction: 0.9, reset_time: new Date(clock + 3600_000).toISOString() }] }],
        }),
        clock,
      );
    };

    await tracker.refreshAgy(readAgy);
    await tracker.refreshAgy(readAgy);
    expect(calls).toBe(1);

    clock += 59_000;
    await tracker.refreshAgy(readAgy);
    expect(calls).toBe(1);

    clock += 2_000;
    await tracker.refreshAgy(readAgy);
    expect(calls).toBe(2);

    tracker.observe(parseCodexRateLimits({ primary: { usedPercent: 20, windowDurationMins: 300, resetsAt: clock + 5000 } }, clock));
    tracker.observe(parseClaudeRateLimit({ status: 'allowed_warning', utilization: 0.85, resetsAt: clock + 1000, rateLimitType: 'five_hour' }, clock));

    const snap1 = tracker.snapshot(clock);
    expect(snap1.providers.map((p) => p.backend)).toEqual(['claude', 'codex', 'antigravity']);

    // Advance past Claude's reset -> Claude warning automatically clears while Codex + Antigravity remain.
    const snap2 = tracker.snapshot(clock + 2000);
    expect(snap2.providers.map((p) => p.backend)).toEqual(['codex', 'antigravity']);
  });
});

describe('streamState and codexState quota propagation', () => {
  it('propagates Claude rate_limit_event into live().quota and preserves limit on rejected', () => {
    const s = initialState();
    const resetSec = Math.floor((NOW + 1800_000) / 1000);

    reduce(s, {
      t: NOW,
      dir: 'out',
      msg: {
        type: 'rate_limit_event',
        rate_limit_info: { status: 'allowed_warning', utilization: 0.88, resetsAt: resetSec, rateLimitType: 'five_hour' },
      },
    });
    const live1 = publicState(s);
    expect(live1.limit).toBeUndefined();
    expect(live1.quota?.status).toBe('warning');
    expect(live1.quota?.remainingPercent).toBe(12);
    expect(live1.quota?.resetsAt).toBe(resetSec * 1000);

    reduce(s, {
      t: NOW + 1000,
      dir: 'out',
      msg: {
        type: 'rate_limit_event',
        rate_limit_info: { status: 'rejected', utilization: 1, resetsAt: resetSec, rateLimitType: 'five_hour' },
      },
    });
    const live2 = publicState(s);
    expect(live2.limit).toEqual({ resetsAt: resetSec, kind: 'five_hour' });
    expect(live2.quota?.status).toBe('limited');
    expect(live2.quota?.remainingPercent).toBe(0);
  });

  it('propagates Codex meta rate_limits and account/rateLimits/updated into live().quota', () => {
    const s = codexInitialState();
    const resetSec = Math.floor((NOW + 7200_000) / 1000);

    codexReduce(s, {
      t: NOW,
      dir: 'meta',
      msg: {
        type: CODEX_RATE_LIMITS_META,
        rateLimits: {
          rateLimits: { primary: { usedPercent: 40, windowDurationMins: 300, resetsAt: resetSec } },
        },
      },
    });
    expect(publicState(s).quota?.remainingPercent).toBe(60);
    expect(publicState(s).quota?.status).toBe('ok');
    expect(publicState(s).limit).toBeUndefined();

    codexReduce(s, {
      t: NOW + 5000,
      dir: 'out',
      msg: {
        method: 'account/rateLimits/updated',
        params: {
          ordinaryUsageAllowed: false,
          rateLimits: { primary: { usedPercent: 100, windowDurationMins: 300, resetsAt: resetSec } },
        },
      },
    });
    const live = publicState(s);
    expect(live.quota?.status).toBe('limited');
    expect(live.quota?.remainingPercent).toBe(0);
    expect(live.limit).toEqual({ resetsAt: resetSec, kind: '5h' });

    // Recovery: healthy rateLimits/updated clears stale s.limit and usage-limit error
    s.error = 'Usage limit reached';
    codexReduce(s, {
      t: NOW + 60_000,
      dir: 'out',
      msg: {
        method: 'account/rateLimits/updated',
        params: {
          ordinaryUsageAllowed: true,
          rateLimits: { primary: { usedPercent: 10, windowDurationMins: 300, resetsAt: resetSec + 3600 } },
        },
      },
    });
    const recovered = publicState(s);
    expect(recovered.quota?.status).toBe('ok');
    expect(recovered.limit).toBeUndefined();
    expect(recovered.error).toBeUndefined();
  });

  it('QuotaTracker preserves monotonic freshness: stale or expired sessions never overwrite or erase newer warnings', () => {
    const tracker = new QuotaTracker({ now: () => NOW });
    const newerWarn = parseCodexRateLimits(
      { primary: { usedPercent: 88, windowDurationMins: 300, resetsAt: Math.floor((NOW + 3600_000) / 1000) } },
      NOW,
    )!;
    const olderOk = parseCodexRateLimits(
      { primary: { usedPercent: 10, windowDurationMins: 300, resetsAt: Math.floor((NOW + 3600_000) / 1000) } },
      NOW - 60_000,
    )!;
    const expiredOld = parseCodexRateLimits(
      { primary: { usedPercent: 5, windowDurationMins: 300, resetsAt: Math.floor((NOW - 10_000) / 1000) } },
      NOW - 120_000,
    )!;

    tracker.observe(newerWarn);
    tracker.observe(olderOk);
    expect(tracker.get('codex')?.status).toBe('warning');
    expect(tracker.get('codex')?.remainingPercent).toBe(12);

    tracker.observe(expiredOld);
    expect(tracker.get('codex')?.status).toBe('warning');
    expect(tracker.get('codex')?.remainingPercent).toBe(12);
  });

  it('tracks per-window freshness so a session with an old 5h OK + newer 7d OK cannot overwrite another session’s newer 5h warning', () => {
    const tracker = new QuotaTracker({ now: () => NOW });
    const reset5h = Math.floor((NOW + 3 * 3600_000) / 1000);
    const reset7d = Math.floor((NOW + 5 * 86_400_000) / 1000);

    // Session A saw 5h OK at t=NOW-200_000, then 7d OK at t=NOW (aggregate updatedAt=NOW)
    const sessA5h = parseClaudeRateLimit({ status: 'allowed', utilization: 0.2, rateLimitType: 'five_hour', resetsAt: reset5h }, NOW - 200_000)!;
    const sessA7d = parseClaudeRateLimit({ status: 'allowed', utilization: 0.3, rateLimitType: 'seven_day', resetsAt: reset7d }, NOW)!;
    const sessAMerged = mergeProviderQuota(sessA5h, sessA7d, NOW);

    // Session B saw 5h warning (12% left) at t=NOW-50_000 (newer than Session A's 5h, older than Session A's 7d)
    const sessBWarn = parseClaudeRateLimit(
      { status: 'allowed_warning', utilization: 0.88, rateLimitType: 'five_hour', resetsAt: reset5h },
      NOW - 50_000,
    )!;

    tracker.observe(sessBWarn);
    tracker.observe(sessAMerged);
    const claude = tracker.get('claude');
    expect(claude?.status).toBe('warning');
    expect(claude?.remainingPercent).toBe(12);
    expect(claude?.windows.find((w) => w.label === '5h')?.remainingPercent).toBe(12);
    expect(claude?.windows.find((w) => w.label === '7d')?.remainingPercent).toBe(70);
  });
});

describe('UI quota helpers', () => {
  it('formats relative reset times and selects urgent providers only for warning/limited', () => {
    expect(formatResetIn(NOW + 2 * 3600_000 + 15 * 60_000, NOW)).toBe('resets in 2h 15m');
    expect(formatResetIn(NOW + 3 * 86_400_000, NOW)).toBe('resets in 3d');
    expect(formatResetIn(NOW - 1000, NOW)).toBe('');
    expect(formatResetIn(undefined, NOW)).toBe('');

    const okClaude = parseClaudeRateLimit({ status: 'allowed', utilization: 0.2, rateLimitType: 'five_hour' }, NOW)!;
    expect(mostUrgentQuota({ providers: [okClaude], updatedAt: NOW }, NOW)).toBeUndefined();

    const warnCodex = parseCodexRateLimits({ primary: { usedPercent: 85, windowDurationMins: 300, resetsAt: NOW + 3600_000 } }, NOW)!;
    expect(mostUrgentQuota({ providers: [okClaude, warnCodex], updatedAt: NOW }, NOW)?.backend).toBe('codex');

    // Composer per-window merge: host has fresher 5h warning (t2), session has older 5h OK (t1) + newer 7d OK (t3)
    const reset5h = Math.floor((NOW + 3 * 3600_000) / 1000);
    const reset7d = Math.floor((NOW + 5 * 86_400_000) / 1000);
    const sess5h = parseClaudeRateLimit({ status: 'allowed', utilization: 0.2, rateLimitType: 'five_hour', resetsAt: reset5h }, NOW - 200_000)!;
    const sess7d = parseClaudeRateLimit({ status: 'allowed', utilization: 0.3, rateLimitType: 'seven_day', resetsAt: reset7d }, NOW)!;
    const liveClaude = mergeProviderQuota(sess5h, sess7d, NOW);
    const hostWarn = parseClaudeRateLimit(
      { status: 'allowed_warning', utilization: 0.88, rateLimitType: 'five_hour', resetsAt: reset5h },
      NOW - 50_000,
    )!;
    const eff = selectEffectiveQuota(liveClaude, hostWarn, NOW);
    expect(eff?.status).toBe('warning');
    expect(eff?.remainingPercent).toBe(12);

    // Minimum-remaining-first reset precedence: 15% in 1h + 5% in 5d -> 5% left resetting in 5d (never 1h)
    const reset1h = Math.floor((NOW + 3600_000) / 1000);
    const reset5d = Math.floor((NOW + 5 * 86_400_000) / 1000);
    const w15 = parseClaudeRateLimit({ status: 'allowed_warning', utilization: 0.85, rateLimitType: 'five_hour', resetsAt: reset1h }, NOW)!;
    const w05 = parseClaudeRateLimit({ status: 'allowed_warning', utilization: 0.95, rateLimitType: 'seven_day', resetsAt: reset5d }, NOW)!;
    const mergedReset = selectEffectiveQuota(w15, w05, NOW);
    expect(mergedReset?.remainingPercent).toBe(5);
    expect(mergedReset?.resetsAt).toBe(reset5d * 1000);
  });
});

describe('ToS-safety static guardrails', () => {
  it('server/quota.ts contains zero forbidden credential, keychain, or private API references', () => {
    const quotaSrc = readFileSync(fileURLToPath(new URL('../server/quota.ts', import.meta.url)), 'utf8');
    const forbidden = [
      'api.anthropic.com',
      'Keychain',
      '.credentials.json',
      'auth.json',
      'usage_EXPERIMENTAL',
      '/api/oauth/usage',
      'api.openai.com',
    ];
    for (const token of forbidden) {
      expect(quotaSrc, `forbidden reference "${token}" found in server/quota.ts`).not.toContain(token);
    }
  });

  it('QuotaSection.tsx never renders dollar cost symbols', () => {
    const uiSrc = readFileSync(fileURLToPath(new URL('../web/src/construct/QuotaSection.tsx', import.meta.url)), 'utf8');
    // Only template-literal `${...}` is allowed; never literal `$` currency formatting.
    const withoutTemplateInterp = uiSrc.replace(/\$\{/g, '');
    expect(withoutTemplateInterp).not.toContain('$');
  });

  it('unlocks Codex named profiles alongside Claude (keeping Antigravity single-profile) and computes Web quota pace ticks cleanly', () => {
    expect(supportsNamedProfiles('claude')).toBe(true);
    expect(supportsNamedProfiles('codex')).toBe(true);
    expect(supportsNamedProfiles('antigravity')).toBe(false);

    expect(quotaProviderName('claude', 'work')).toBe('Claude · work');
    expect(quotaProviderName('codex', 'work')).toBe('Codex · work');
    expect(quotaProviderName('codex', 'main')).toBe('Codex');
    expect(quotaProviderName('antigravity', 'work')).toBe('Antigravity');

    const snapNow = NOW;
    const codexWorkQuota = parseCodexRateLimits(
      {
        primary: {
          usedPercent: 88,
          windowDurationMins: 300,
          resetsAt: Math.floor((snapNow + 2 * 3600_000) / 1000),
        },
      },
      snapNow,
      'work',
    )!;
    const codexMainQuota = parseCodexRateLimits(
      {
        primary: {
          usedPercent: 20,
          windowDurationMins: 300,
          resetsAt: Math.floor((snapNow + 2 * 3600_000) / 1000),
        },
      },
      snapNow,
    )!;

    // primaryQuotaPace selects active window elapsedFraction * 100% and concise paceLabel
    const pace = primaryQuotaPace(codexWorkQuota);
    expect(pace).toBeDefined();
    expect(pace!.elapsedPercent).toBeCloseTo(60, 0);
    expect(pace!.tone).toBe('orange');
    expect(pace!.paceLabel).toMatch(/hits limit before reset/i);
    expect(pace!.runsOutAt).toBeGreaterThan(snapNow);

    // Stale observations omit pace ticks cleanly
    expect(primaryQuotaPace({ ...codexWorkQuota, stale: true })).toBeUndefined();

    // rankCarryTargets ranks both Claude and Codex named profiles cleanly while excluding active profile
    const ranked = rankCarryTargets({
      backends: [
        { id: 'claude', label: 'Claude Code', ready: true, models: [] },
        { id: 'codex', label: 'Codex', ready: true, models: [] },
        { id: 'antigravity', label: 'Antigravity', ready: true, models: [] },
      ],
      profiles: [{ name: 'main', ready: true }],
      codexProfiles: [
        { name: 'main', ready: true },
        { name: 'work', ready: true },
      ],
      snapshot: {
        providers: [codexMainQuota, codexWorkQuota],
        updatedAt: snapNow,
      },
      excludeBackend: 'codex',
      excludeProfile: 'work',
      now: snapNow,
    });

    expect(ranked.some((t) => t.backend === 'codex' && t.profileName === 'main' && t.label === 'Codex · Default')).toBe(true);
    expect(ranked.some((t) => t.backend === 'codex' && t.profileName === 'work')).toBe(false);
    // Codex Default (80% left, tier 0) ranks ahead of Claude/Antigravity (unknown, tier 1)
    expect(ranked[0]?.backend).toBe('codex');
    expect(ranked[0]?.profileName).toBe('main');
    expect(ranked[0]?.headroomText).toBe('80% left');

    // P2-10: Secondary-only signed-in Codex profile resolves explicitly instead of targeting logged-out main!
    expect(
      preferredReadyProfile(
        'codex',
        [{ name: 'main', ready: true }],
        [
          { name: 'main', ready: false, reason: 'Not logged in' },
          { name: 'work', ready: true },
        ],
      ),
    ).toBe('work');
    expect(
      preferredReadyProfile(
        'codex',
        [{ name: 'main', ready: true }],
        [
          { name: 'main', ready: true },
          { name: 'work', ready: true },
        ],
      ),
    ).toBeUndefined();
    expect(
      preferredReadyProfile('antigravity', [{ name: 'main', ready: false }], [{ name: 'work', ready: true }]),
    ).toBeUndefined();
  });
});
