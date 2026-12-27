// Host-owned Scheduled Autonomous Routines (`RoutineScheduler`, zero-dependency schedule parser,
// Quota-Pace Guard, overlap & sleep catch-up safety, and Quiet-by-default ADHD surfacing).
//
// Security & reliability invariants (AGENTS.md):
// - Only authenticated human HTTP actions can enable/arm a routine or set `checkCommand`.
// - Agents may ONLY draft routines (`enabled: false`, `draftedBy: 'agent:<sessionId>'`,
//   zero `checkCommand`, validated `cwd`) via MCP `draft_routine` — never arming unattended runs.
// - Quiet by default: completed runs with zero code changes auto-archive their temporary WorkItem
//   so `Tasks → Now` stays 100% uncluttered, while runs with changes or blockers surface cleanly.

import { randomUUID } from 'node:crypto';
import { existsSync, realpathSync, statSync } from 'node:fs';
import {
  BACKENDS,
  ROUTINE_SESSION_MODES,
  sanitizeModelId,
  type BackendId,
  type CreateRoutineRequest,
  type GoalRecord,
  type ParseRoutineScheduleResult,
  type ProviderQuota,
  type RoutineRecord,
  type RoutineRunRecord,
  type RoutineRunStatus,
  type RoutineRunTrigger,
  type RoutineScheduleSpec,
  type RoutineSessionMode,
  type UpdateRoutineRequest,
} from '../shared/types.ts';
import { normalizeProfile } from '../shared/profiles.ts';
import type { Db } from './db.ts';
import { DriveError } from './driver.ts';
import { evaluateGoalQuotaPace, sanitizeCheckCommand } from './goals.ts';
import { oplog } from './oplog.ts';
import { DEFAULT_SPACE_ID } from './spaces.ts';
import { resolveProjectKey } from './work.ts';

export const MIN_ROUTINE_INTERVAL_MINUTES = 15;
export const MAX_ROUTINE_INTERVAL_MINUTES = 168 * 60; // 7 days (168h)
export const MIN_ROUTINE_TURNS = 1;
export const MAX_ROUTINE_TURNS = 20;
export const DEFAULT_ROUTINE_TURNS = 6;
export const MIN_ROUTINE_WALL_MS = 5 * 60_000;
export const MAX_ROUTINE_WALL_MS = 120 * 60_000;
export const DEFAULT_ROUTINE_WALL_MS = 30 * 60_000;
export const ROUTINE_POLL_MS = 15_000;
export const ROUTINE_CATCHUP_WINDOW_MS = 12 * 60 * 60_000; // 12 hours
export const ROUTINE_CATCHUP_LAG_THRESHOLD_MS = 60_000; // > 1m behind scheduled slot -> catchup
export const MAX_ROUTINE_TITLE_CHARS = 120;
export const MAX_ROUTINE_PROMPT_CHARS = 4000;
export const MAX_ROUTINE_SCHEDULE_CHARS = 160;
export const MAX_ROUTINE_SUMMARY_CHARS = 500;
export const MAX_ROUTINE_REASON_CHARS = 300;
export const SAFE_ROUTINE_ID_RE = /^[\w:.-]{1,80}$/;

const DAY_SHORT = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'] as const;

const DAY_NAME_MAP: Record<string, number> = {
  sun: 0,
  sunday: 0,
  sundays: 0,
  mon: 1,
  monday: 1,
  mondays: 1,
  tue: 2,
  tues: 2,
  tuesday: 2,
  tuesdays: 2,
  wed: 3,
  weds: 3,
  wednesday: 3,
  wednesdays: 3,
  thu: 4,
  thur: 4,
  thurs: 4,
  thursday: 4,
  thursdays: 4,
  fri: 5,
  friday: 5,
  fridays: 5,
  sat: 6,
  saturday: 6,
  saturdays: 6,
};

const MONTH_NAME_MAP: Record<string, number> = {
  jan: 1,
  feb: 2,
  mar: 3,
  apr: 4,
  may: 5,
  jun: 6,
  jul: 7,
  aug: 8,
  sep: 9,
  oct: 10,
  nov: 11,
  dec: 12,
};

const CRON_DOW_NAME_MAP: Record<string, number> = {
  sun: 0,
  mon: 1,
  tue: 2,
  wed: 3,
  thu: 4,
  fri: 5,
  sat: 6,
};

function pad2(n: number): string {
  return String(Math.floor(n)).padStart(2, '0');
}

function formatHm(hour: number, minute: number): string {
  return `${pad2(hour)}:${pad2(minute)}`;
}

function formatIntervalLabel(intervalMinutes: number): string {
  if (intervalMinutes % 1440 === 0 && intervalMinutes >= 1440) {
    const days = intervalMinutes / 1440;
    return days === 1 ? 'Every 24h' : `Every ${days}d`;
  }
  if (intervalMinutes % 60 === 0) {
    return `Every ${intervalMinutes / 60}h`;
  }
  if (intervalMinutes > 60) {
    const h = Math.floor(intervalMinutes / 60);
    const m = intervalMinutes % 60;
    return `Every ${h}h ${m}m`;
  }
  return `Every ${intervalMinutes}m`;
}

function parseTimeOfDay(raw: string): { hour: number; minute: number } | undefined {
  const s = raw.trim().toLowerCase();
  if (!s) return undefined;
  if (s === 'noon') return { hour: 12, minute: 0 };
  if (s === 'midnight') return { hour: 0, minute: 0 };

  const m = /^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$/.exec(s);
  if (!m) return undefined;
  let hour = Number(m[1]);
  const minute = m[2] !== undefined ? Number(m[2]) : 0;
  const meridiem = m[3];

  if (!Number.isInteger(hour) || !Number.isInteger(minute) || minute < 0 || minute > 59) {
    return undefined;
  }

  if (meridiem) {
    if (hour < 1 || hour > 12) return undefined;
    if (meridiem === 'am') {
      hour = hour === 12 ? 0 : hour;
    } else {
      hour = hour === 12 ? 12 : hour + 12;
    }
  } else {
    if (hour < 0 || hour > 23) return undefined;
  }

  return { hour, minute };
}

interface ParsedCronFields {
  minutes: Set<number>;
  hours: Set<number>;
  doms: Set<number>;
  months: Set<number>;
  dows: Set<number>;
  domWild: boolean;
  dowWild: boolean;
}

function parseCronField(
  token: string,
  min: number,
  max: number,
  opts?: { names?: Record<string, number>; wrap7To0?: boolean },
): { values: Set<number>; wildcard: boolean } | undefined {
  const trimmed = token.trim().toLowerCase();
  if (!trimmed) return undefined;

  const parseAtom = (raw: string): number | undefined => {
    if (opts?.names && Object.prototype.hasOwnProperty.call(opts.names, raw)) {
      return opts.names[raw];
    }
    if (!/^\d+$/.test(raw)) return undefined;
    const n = Number(raw);
    if (!Number.isInteger(n) || n < min || n > max) return undefined;
    return n;
  };

  const addVal = (set: Set<number>, n: number) => {
    set.add(opts?.wrap7To0 && n === 7 ? 0 : n);
  };

  const values = new Set<number>();
  const parts = trimmed.split(',');
  let wildcard = parts.length === 1 && (trimmed === '*' || trimmed.startsWith('*/'));

  for (const part of parts) {
    if (!part) return undefined;
    const slashParts = part.split('/');
    if (slashParts.length > 2) return undefined;

    const rangeExpr = slashParts[0]!;
    let step = 1;
    if (slashParts.length === 2) {
      if (!/^\d+$/.test(slashParts[1]!)) return undefined;
      step = Number(slashParts[1]!);
      if (!Number.isInteger(step) || step <= 0) return undefined;
    }

    if (rangeExpr === '*') {
      for (let v = min; v <= max; v += step) addVal(values, v);
      continue;
    }

    const dashParts = rangeExpr.split('-');
    if (dashParts.length === 1) {
      const start = parseAtom(dashParts[0]!);
      if (start === undefined) return undefined;
      if (slashParts.length === 2) {
        for (let v = start; v <= max; v += step) addVal(values, v);
      } else {
        addVal(values, start);
      }
      continue;
    }

    if (dashParts.length === 2) {
      const start = parseAtom(dashParts[0]!);
      const end = parseAtom(dashParts[1]!);
      if (start === undefined || end === undefined) return undefined;
      // Allow 5-7 or fri-sun (where 7 means Sunday) in dow fields.
      if (start > end) return undefined;
      for (let v = start; v <= end; v += step) addVal(values, v);
      continue;
    }

    return undefined;
  }

  if (values.size === 0) return undefined;
  if (trimmed !== '*') wildcard = false;
  return { values, wildcard };
}

function parseCronExpression(expr: string): ParsedCronFields | undefined {
  const parts = expr.trim().split(/\s+/);
  if (parts.length !== 5) return undefined;
  const minF = parseCronField(parts[0]!, 0, 59);
  const hourF = parseCronField(parts[1]!, 0, 23);
  const domF = parseCronField(parts[2]!, 1, 31);
  const monF = parseCronField(parts[3]!, 1, 12, { names: MONTH_NAME_MAP });
  const dowF = parseCronField(parts[4]!, 0, 7, { names: CRON_DOW_NAME_MAP, wrap7To0: true });
  if (!minF || !hourF || !domF || !monF || !dowF) return undefined;
  return {
    minutes: minF.values,
    hours: hourF.values,
    doms: domF.values,
    months: monF.values,
    dows: dowF.values,
    domWild: domF.wildcard,
    dowWild: dowF.wildcard,
  };
}

function formatCronLabel(normalizedCron: string, parsed: ParsedCronFields): string {
  // Recognize common friendly cron patterns while preserving exact cron semantics.
  if (parsed.domWild && parsed.months.size === 12 && parsed.minutes.size === 1 && parsed.hours.size === 1) {
    const h = [...parsed.hours][0]!;
    const m = [...parsed.minutes][0]!;
    if (parsed.dowWild) return `Daily ${formatHm(h, m)}`;
    const sorted = [...parsed.dows].sort((a, b) => a - b);
    if (sorted.length === 5 && sorted.join(',') === '1,2,3,4,5') {
      return `Weekdays ${formatHm(h, m)}`;
    }
    if (sorted.length > 0 && sorted.length <= 4) {
      return `${sorted.map((d) => DAY_SHORT[d]).join(', ')} ${formatHm(h, m)}`;
    }
  }
  return `Cron ${normalizedCron}`;
}

function parseDayList(raw: string): number[] | undefined {
  const cleaned = raw
    .trim()
    .toLowerCase()
    .replace(/\band\b/g, ',')
    .replace(/&/g, ',');
  if (!cleaned) return undefined;
  const tokens = cleaned
    .split(/[\s,]+/)
    .map((t) => t.trim())
    .filter(Boolean);
  if (tokens.length === 0) return undefined;

  const days = new Set<number>();
  for (const tok of tokens) {
    const mapped = DAY_NAME_MAP[tok];
    if (mapped === undefined) return undefined;
    days.add(mapped);
  }
  return [...days].sort((a, b) => a - b);
}

/**
 * Deterministic next-fire timestamp (epoch ms) strictly greater than `fromMs`.
 * Handles `interval`, `daily`, `weekdays`, `weekly`, and standard 5-field `cron`.
 */
export function computeNextRunAt(spec: RoutineScheduleSpec, fromMs: number): number {
  const baseMs = Number.isFinite(fromMs) ? Math.floor(fromMs) : Date.now();

  if (spec.kind === 'interval') {
    const mins = Math.max(
      MIN_ROUTINE_INTERVAL_MINUTES,
      Math.min(MAX_ROUTINE_INTERVAL_MINUTES, Math.round(spec.intervalMinutes ?? 60)),
    );
    return baseMs + mins * 60_000;
  }

  if (spec.kind === 'daily' || spec.kind === 'weekdays' || spec.kind === 'weekly') {
    const hour = Math.max(0, Math.min(23, Math.floor(spec.hour ?? 9)));
    const minute = Math.max(0, Math.min(59, Math.floor(spec.minute ?? 0)));
    const allowedDays =
      spec.kind === 'daily'
        ? null
        : spec.kind === 'weekdays'
          ? new Set([1, 2, 3, 4, 5])
          : new Set((spec.days && spec.days.length > 0 ? spec.days : [1]).filter((d) => d >= 0 && d <= 6));

    if (allowedDays && allowedDays.size === 0) {
      throw new Error('Weekly schedule must include at least one day of the week.');
    }

    const baseDate = new Date(baseMs);
    for (let dayOffset = 0; dayOffset <= 14; dayOffset++) {
      const candidate = new Date(
        baseDate.getFullYear(),
        baseDate.getMonth(),
        baseDate.getDate() + dayOffset,
        hour,
        minute,
        0,
        0,
      );
      if (candidate.getTime() <= baseMs) continue;
      if (allowedDays && !allowedDays.has(candidate.getDay())) continue;
      return candidate.getTime();
    }
    throw new Error(`Could not compute next run for schedule: ${spec.label}`);
  }

  if (spec.kind === 'cron') {
    const parsed = spec.cron ? parseCronExpression(spec.cron) : undefined;
    if (!parsed) {
      throw new Error(`Invalid cron expression: ${spec.cron ?? ''}`);
    }
    // Start at the next whole minute strictly > baseMs.
    const startMs = Math.floor(baseMs / 60_000) * 60_000 + 60_000;
    const cursor = new Date(startMs);
    cursor.setSeconds(0, 0);
    const maxYear = cursor.getFullYear() + 5;

    let guard = 0;
    while (cursor.getFullYear() <= maxYear && guard < 100_000) {
      guard++;
      const month = cursor.getMonth() + 1; // 1..12
      if (!parsed.months.has(month)) {
        cursor.setMonth(cursor.getMonth() + 1, 1);
        cursor.setHours(0, 0, 0, 0);
        continue;
      }

      const dom = cursor.getDate();
      const dow = cursor.getDay();
      const domMatch = parsed.doms.has(dom);
      const dowMatch = parsed.dows.has(dow);
      const dayMatches =
        parsed.domWild && parsed.dowWild
          ? true
          : parsed.domWild
            ? dowMatch
            : parsed.dowWild
              ? domMatch
              : domMatch || dowMatch;

      if (!dayMatches) {
        cursor.setDate(cursor.getDate() + 1);
        cursor.setHours(0, 0, 0, 0);
        continue;
      }

      const hour = cursor.getHours();
      if (!parsed.hours.has(hour)) {
        cursor.setHours(hour + 1, 0, 0, 0);
        continue;
      }

      const minute = cursor.getMinutes();
      if (!parsed.minutes.has(minute)) {
        cursor.setMinutes(minute + 1, 0, 0);
        continue;
      }

      if (cursor.getTime() > baseMs) {
        return cursor.getTime();
      }
      cursor.setMinutes(cursor.getMinutes() + 1, 0, 0);
    }

    throw new Error(`Cron schedule never matches within 5 years: ${spec.cron}`);
  }

  throw new Error(`Unsupported schedule kind: ${String((spec as { kind?: unknown }).kind)}`);
}

/**
 * Parses natural-language schedule expressions and standard 5-field cron into a canonical
 * `RoutineScheduleSpec` + deterministic `nextRunAt`. Zero external npm dependencies.
 */
export function parseRoutineSchedule(input: string, nowMs = Date.now()): ParseRoutineScheduleResult {
  if (typeof input !== 'string') {
    return { ok: false, error: 'Enter a schedule like "every weekday at 9" or "0 2 * * 1-5".' };
  }
  const normalized = input.trim().replace(/\s+/g, ' ');
  if (!normalized) {
    return { ok: false, error: 'Schedule is required.' };
  }
  if (normalized.length > MAX_ROUTINE_SCHEDULE_CHARS) {
    return { ok: false, error: `Schedule must be ${MAX_ROUTINE_SCHEDULE_CHARS} characters or fewer.` };
  }

  const lower = normalized.toLowerCase();

  // 1. Standard 5-field cron (e.g. "0 2 * * 1-5", "*/30 * * * *").
  const cronTokens = lower.split(' ');
  if (cronTokens.length === 5 && /^[\d*a-z,/ -]+$/.test(lower)) {
    const parsedCron = parseCronExpression(lower);
    if (parsedCron) {
      const spec: RoutineScheduleSpec = {
        kind: 'cron',
        cron: lower,
        label: formatCronLabel(lower, parsedCron),
      };
      try {
        const nextRunAt = computeNextRunAt(spec, nowMs);
        return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt };
      } catch (err) {
        return { ok: false, error: err instanceof Error ? err.message : 'Invalid cron schedule.' };
      }
    }
    // If all 5 tokens look like cron syntax (contain digits, *, /, -), return a clear cron error.
    if (cronTokens.every((t) => /^[\d*,/-]+$/.test(t))) {
      return { ok: false, error: `Invalid 5-field cron expression: "${normalized}".` };
    }
  }

  // 2. Interval phrases: "every 4 hours", "every 30 minutes", "every hour", "hourly", "every 2 days".
  if (lower === 'hourly' || lower === 'every hour' || lower === 'every hr') {
    const spec: RoutineScheduleSpec = {
      kind: 'interval',
      intervalMinutes: 60,
      label: formatIntervalLabel(60),
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  const intervalMatch = /^every\s+(\d+)\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)$/.exec(lower);
  if (intervalMatch) {
    const amount = Number(intervalMatch[1]);
    const unit = intervalMatch[2]!;
    const mult = unit.startsWith('d') ? 1440 : unit.startsWith('h') ? 60 : 1;
    const totalMinutes = amount * mult;
    if (!Number.isFinite(totalMinutes) || totalMinutes < MIN_ROUTINE_INTERVAL_MINUTES || totalMinutes > MAX_ROUTINE_INTERVAL_MINUTES) {
      return {
        ok: false,
        error: `Interval must be between ${MIN_ROUTINE_INTERVAL_MINUTES} minutes and ${MAX_ROUTINE_INTERVAL_MINUTES / 60} hours.`,
      };
    }
    const spec: RoutineScheduleSpec = {
      kind: 'interval',
      intervalMinutes: totalMinutes,
      label: formatIntervalLabel(totalMinutes),
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  // 3. Shorthand daily phrases: "every morning", "every night", "nightly", "every evening".
  const shorthandMatch = /^(?:every\s+(morning|night|evening)|nightly)(?:\s+at\s+(.+))?$/.exec(lower);
  if (shorthandMatch) {
    const period = shorthandMatch[1] ?? 'night';
    const explicitTime = shorthandMatch[2];
    const parsedTime = explicitTime
      ? parseTimeOfDay(explicitTime)
      : period === 'morning'
        ? { hour: 8, minute: 0 }
        : period === 'evening'
          ? { hour: 20, minute: 0 }
          : { hour: 2, minute: 0 };
    if (!parsedTime) {
      return { ok: false, error: `Could not understand time "${explicitTime}".` };
    }
    const spec: RoutineScheduleSpec = {
      kind: 'daily',
      hour: parsedTime.hour,
      minute: parsedTime.minute,
      label: `Daily ${formatHm(parsedTime.hour, parsedTime.minute)}`,
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  // 4. Daily phrases: "every day at 2am", "daily at 02:00", "daily", "every day".
  const dailyMatch = /^(?:every\s+day|daily)(?:\s+at\s+(.+))?$/.exec(lower);
  if (dailyMatch) {
    const parsedTime = dailyMatch[1] ? parseTimeOfDay(dailyMatch[1]) : { hour: 9, minute: 0 };
    if (!parsedTime) {
      return { ok: false, error: `Could not understand time "${dailyMatch[1]}".` };
    }
    const spec: RoutineScheduleSpec = {
      kind: 'daily',
      hour: parsedTime.hour,
      minute: parsedTime.minute,
      label: `Daily ${formatHm(parsedTime.hour, parsedTime.minute)}`,
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  // 5. Weekdays phrases: "every weekday at 9", "weekdays at 9:30", "every weekday at 5pm", "weekdays".
  const weekdaysMatch = /^(?:every\s+weekdays?|weekdays?)(?:\s+at\s+(.+))?$/.exec(lower);
  if (weekdaysMatch) {
    const parsedTime = weekdaysMatch[1] ? parseTimeOfDay(weekdaysMatch[1]) : { hour: 9, minute: 0 };
    if (!parsedTime) {
      return { ok: false, error: `Could not understand time "${weekdaysMatch[1]}".` };
    }
    const spec: RoutineScheduleSpec = {
      kind: 'weekdays',
      hour: parsedTime.hour,
      minute: parsedTime.minute,
      days: [1, 2, 3, 4, 5],
      label: `Weekdays ${formatHm(parsedTime.hour, parsedTime.minute)}`,
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  // 6. Weekends phrases: "every weekend at 10", "weekends at 10:30".
  const weekendsMatch = /^(?:every\s+weekends?|weekends?)(?:\s+at\s+(.+))?$/.exec(lower);
  if (weekendsMatch) {
    const parsedTime = weekendsMatch[1] ? parseTimeOfDay(weekendsMatch[1]) : { hour: 10, minute: 0 };
    if (!parsedTime) {
      return { ok: false, error: `Could not understand time "${weekendsMatch[1]}".` };
    }
    const spec: RoutineScheduleSpec = {
      kind: 'weekly',
      hour: parsedTime.hour,
      minute: parsedTime.minute,
      days: [0, 6],
      label: `Sun, Sat ${formatHm(parsedTime.hour, parsedTime.minute)}`,
    };
    return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
  }

  // 7. Weekly day lists: "every monday at 10", "every mon, wed and fri at 8:30", "mon, wed, fri at 9am".
  const weeklyMatch = /^(?:every\s+|weekly\s+on\s+|on\s+)?([a-z,\s&]+?)(?:\s+at\s+(.+))?$/.exec(lower);
  if (weeklyMatch) {
    const days = parseDayList(weeklyMatch[1]!);
    if (days && days.length > 0) {
      const parsedTime = weeklyMatch[2] ? parseTimeOfDay(weeklyMatch[2]) : { hour: 9, minute: 0 };
      if (!parsedTime) {
        return { ok: false, error: `Could not understand time "${weeklyMatch[2]}".` };
      }
      const isWeekdays = days.length === 5 && days.join(',') === '1,2,3,4,5';
      const isDaily = days.length === 7;
      const spec: RoutineScheduleSpec = isDaily
        ? {
            kind: 'daily',
            hour: parsedTime.hour,
            minute: parsedTime.minute,
            label: `Daily ${formatHm(parsedTime.hour, parsedTime.minute)}`,
          }
        : isWeekdays
          ? {
              kind: 'weekdays',
              hour: parsedTime.hour,
              minute: parsedTime.minute,
              days: [1, 2, 3, 4, 5],
              label: `Weekdays ${formatHm(parsedTime.hour, parsedTime.minute)}`,
            }
          : {
              kind: 'weekly',
              hour: parsedTime.hour,
              minute: parsedTime.minute,
              days,
              label: `${days.map((d) => DAY_SHORT[d]).join(', ')} ${formatHm(parsedTime.hour, parsedTime.minute)}`,
            };
      return { ok: true, scheduleText: normalized, scheduleSpec: spec, nextRunAt: computeNextRunAt(spec, nowMs) };
    }
  }

  return {
    ok: false,
    error: 'Could not understand schedule. Try "every weekday at 9", "every night at 2am", "every 4 hours", or 5-field cron.',
  };
}

/**
 * Splits natural one-line routine input like `"every weekday at 9, check flaky tests"` or
 * `"every night at 2am: clean dead code"` into `{ scheduleText, prompt }` when a leading
 * schedule clause is detected; returns `null` if no leading schedule clause is found.
 */
export function splitNaturalRoutineInput(raw: string): { scheduleText: string; prompt: string } | null {
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;

  // 1. Check explicit delimiters (`,`, `:`, `—`, `–`, ` - `) from longest valid schedule prefix
  // so multi-day lists like "every mon, wed and fri at 8:30, run lint" never split mid-schedule.
  const splitPositions: number[] = [];
  for (let i = 1; i < trimmed.length - 1; i++) {
    const ch = trimmed[i]!;
    if (ch === ',' || ch === '—' || ch === '–') {
      splitPositions.push(i);
    } else if (ch === ':') {
      // Skip HH:MM colons between digits (e.g. "9:30").
      const prev = trimmed[i - 1] ?? '';
      const next = trimmed[i + 1] ?? '';
      if (!(/\d/.test(prev) && /\d/.test(next))) {
        splitPositions.push(i);
      }
    } else if (ch === '-' && trimmed[i - 1] === ' ' && trimmed[i + 1] === ' ') {
      splitPositions.push(i);
    }
  }

  for (let k = splitPositions.length - 1; k >= 0; k--) {
    const pos = splitPositions[k]!;
    const left = trimmed.slice(0, pos).trim();
    const right = trimmed.slice(pos + 1).trim();
    if (!left || !right) continue;
    const parsed = parseRoutineSchedule(left);
    if (parsed.ok) {
      return { scheduleText: left, prompt: right };
    }
  }

  // 2. Fallback: unpunctuated leading schedule clause (e.g. "every weekday at 9 check flaky tests").
  const words = trimmed.split(/\s+/);
  if (words.length >= 3) {
    const maxPrefixWords = Math.min(words.length - 1, 10);
    for (let count = maxPrefixWords; count >= 2; count--) {
      const left = words.slice(0, count).join(' ');
      const right = words.slice(count).join(' ').trim();
      if (!right) continue;
      const parsed = parseRoutineSchedule(left);
      if (parsed.ok) {
        return { scheduleText: left, prompt: right };
      }
    }
  }

  return null;
}

// ---- SQLite Row Mapping & Helpers ---------------------------------------------------------

interface RoutineDbRow {
  id: string;
  space_id: string;
  title: string;
  prompt: string;
  cwd: string;
  project_key: string | null;
  backend: string;
  profile: string | null;
  model: string | null;
  session_mode: string;
  schedule_text: string;
  schedule_spec_json: string;
  timezone: string;
  enabled: number;
  drafted_by: string | null;
  skip_when_quota_tight: number;
  check_command: string | null;
  max_turns: number;
  max_wall_ms: number;
  rolling_session_id: string | null;
  next_run_at: number | null;
  last_run_at: number | null;
  last_run_id: string | null;
  last_run_status: string | null;
  last_summary: string | null;
  revision: number;
  created_at: number;
  updated_at: number;
  archived_at: number | null;
}

interface RoutineRunDbRow {
  id: string;
  routine_id: string;
  trigger: string;
  status: string;
  started_at: number;
  finished_at: number | null;
  session_id: string | null;
  goal_id: string | null;
  work_id: string | null;
  worktree_path: string | null;
  summary: string | null;
  reason: string | null;
  has_changes: number | null;
  surfaced_to_now: number | null;
}

function defaultHostTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || 'UTC';
  } catch {
    return 'UTC';
  }
}

function validateTimezone(raw: unknown): string {
  if (raw === undefined || raw === null || raw === '') return defaultHostTimezone();
  if (typeof raw !== 'string') throw new DriveError(400, 'Timezone must be a string.');
  const trimmed = raw.trim();
  if (!trimmed || trimmed.length > 64) throw new DriveError(400, 'Invalid timezone.');
  try {
    Intl.DateTimeFormat(undefined, { timeZone: trimmed });
    return trimmed;
  } catch {
    throw new DriveError(400, `Unknown timezone: ${trimmed}`);
  }
}

function deriveRoutineTitle(rawTitle: unknown, prompt: string): string {
  if (typeof rawTitle === 'string' && rawTitle.trim()) {
    return rawTitle.trim().slice(0, MAX_ROUTINE_TITLE_CHARS);
  }
  const firstLine = prompt
    .split(/\r?\n/)
    .map((l) => l.trim())
    .find(Boolean) ?? 'Routine';
  return firstLine.slice(0, 72);
}

function clampTurns(raw: unknown, fallback = DEFAULT_ROUTINE_TURNS): number {
  if (raw === undefined || raw === null) return fallback;
  if (typeof raw !== 'number' || !Number.isFinite(raw)) {
    throw new DriveError(400, 'maxTurns must be a number.');
  }
  return Math.max(MIN_ROUTINE_TURNS, Math.min(MAX_ROUTINE_TURNS, Math.floor(raw)));
}

function clampWallMs(raw: unknown, fallback = DEFAULT_ROUTINE_WALL_MS): number {
  if (raw === undefined || raw === null) return fallback;
  if (typeof raw !== 'number' || !Number.isFinite(raw)) {
    throw new DriveError(400, 'maxWallMs must be a number.');
  }
  return Math.max(MIN_ROUTINE_WALL_MS, Math.min(MAX_ROUTINE_WALL_MS, Math.floor(raw)));
}

function normalizeBackend(raw: unknown, fallback: BackendId = 'claude'): BackendId {
  if (raw === undefined || raw === null || raw === '') return fallback;
  if (typeof raw === 'string' && (BACKENDS as readonly string[]).includes(raw)) {
    return raw as BackendId;
  }
  throw new DriveError(400, `Unsupported backend: ${String(raw)}`);
}

function normalizeSessionMode(raw: unknown, fallback: RoutineSessionMode = 'fresh_worktree'): RoutineSessionMode {
  if (raw === undefined || raw === null || raw === '') return fallback;
  if (typeof raw === 'string' && (ROUTINE_SESSION_MODES as readonly string[]).includes(raw)) {
    return raw as RoutineSessionMode;
  }
  throw new DriveError(400, `Unsupported sessionMode: ${String(raw)}`);
}

function rowToRoutine(row: RoutineDbRow): RoutineRecord {
  let scheduleSpec: RoutineScheduleSpec;
  try {
    scheduleSpec = JSON.parse(row.schedule_spec_json) as RoutineScheduleSpec;
  } catch {
    scheduleSpec = { kind: 'daily', hour: 9, minute: 0, label: row.schedule_text };
  }
  return {
    id: row.id,
    spaceId: row.space_id,
    title: row.title,
    prompt: row.prompt,
    cwd: row.cwd,
    ...(row.project_key ? { projectKey: row.project_key } : {}),
    backend: (BACKENDS as readonly string[]).includes(row.backend) ? (row.backend as BackendId) : 'claude',
    ...(row.profile ? { profile: row.profile } : {}),
    ...(row.model ? { model: row.model } : {}),
    sessionMode: row.session_mode === 'rolling_session' ? 'rolling_session' : 'fresh_worktree',
    scheduleText: row.schedule_text,
    scheduleSpec,
    timezone: row.timezone,
    enabled: row.enabled === 1,
    ...(row.drafted_by ? { draftedBy: row.drafted_by } : {}),
    skipWhenQuotaTight: row.skip_when_quota_tight === 1,
    ...(row.check_command ? { checkCommand: row.check_command } : {}),
    maxTurns: row.max_turns,
    maxWallMs: row.max_wall_ms,
    ...(row.rolling_session_id ? { rollingSessionId: row.rolling_session_id } : {}),
    ...(row.next_run_at != null ? { nextRunAt: row.next_run_at } : {}),
    ...(row.last_run_at != null ? { lastRunAt: row.last_run_at } : {}),
    ...(row.last_run_id ? { lastRunId: row.last_run_id } : {}),
    ...(row.last_run_status ? { lastRunStatus: row.last_run_status as RoutineRunStatus } : {}),
    ...(row.last_summary ? { lastSummary: row.last_summary } : {}),
    revision: row.revision,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    ...(row.archived_at != null ? { archivedAt: row.archived_at } : {}),
  };
}

function rowToRun(row: RoutineRunDbRow): RoutineRunRecord {
  return {
    id: row.id,
    routineId: row.routine_id,
    trigger: row.trigger as RoutineRunTrigger,
    status: row.status as RoutineRunStatus,
    startedAt: row.started_at,
    ...(row.finished_at != null ? { finishedAt: row.finished_at } : {}),
    ...(row.session_id ? { sessionId: row.session_id } : {}),
    ...(row.goal_id ? { goalId: row.goal_id } : {}),
    ...(row.work_id ? { workId: row.work_id } : {}),
    ...(row.worktree_path ? { worktreePath: row.worktree_path } : {}),
    ...(row.summary ? { summary: row.summary } : {}),
    ...(row.reason ? { reason: row.reason } : {}),
    ...(row.has_changes != null ? { hasChanges: row.has_changes === 1 } : {}),
    ...(row.surfaced_to_now != null ? { surfacedToNow: row.surfaced_to_now === 1 } : {}),
  };
}

// ---- RoutineScheduler Runtime -------------------------------------------------------------

export interface RoutineLaunchResult {
  sessionId: string;
  goalId: string;
  workId?: string;
  worktreePath?: string;
}

export interface RoutineSchedulerDeps {
  db: Db;
  now?: () => number;
  pollMs?: number;
  /** Optional validator ensuring `cwd` is inside allowed workspace folders (for human + agent safety). */
  isAllowedCwd?: (cwd: string, context: { actor: string; callerSessionId?: string }) => boolean | Promise<boolean>;
  /** Reads live ToS-safe provider quota for the routine's backend + profile. */
  quotaProvider?: (backend: BackendId, profile?: string) => ProviderQuota | undefined;
  /** True when a rolling session currently has an active turn or open Goal in progress. */
  isSessionBusy?: (sessionId: string) => boolean;
  /** Launches a routine run via GoalEngine + WorkLedger (fresh CoW worktree or rolling session). */
  launchRun: (input: {
    routine: RoutineRecord;
    runId: string;
    trigger: RoutineRunTrigger;
  }) => Promise<RoutineLaunchResult>;
  /** Inspects a Goal by ID (used during startup recovery). */
  getGoal?: (goalId: string) => GoalRecord | undefined;
  /** True when a session is still alive/known in the driver (used during startup recovery). */
  hasSession?: (sessionId: string) => boolean;
  /** Returns whether the routine's worktree/repo has uncommitted changes or commits ahead of base. */
  detectChanges: (input: {
    routine: RoutineRecord;
    run: RoutineRunRecord;
    goal: GoalRecord;
  }) => Promise<boolean>;
  /** Auto-archives the temporary WorkItem when a routine run finishes quietly with zero changes. */
  archiveWorkItem: (workId: string, actor: string) => void;
  /** Called whenever routines or runs mutate so the host broadcasts `{ type: 'routines_updated' }` over SSE. */
  onChange?: (routineId?: string) => void;
}

export class RoutineScheduler {
  private readonly db: Db;
  private readonly deps: RoutineSchedulerDeps;
  private readonly now: () => number;
  private readonly pollMs: number;
  private timer: NodeJS.Timeout | undefined;
  private ticking = false;
  private readonly inFlightRoutines = new Set<string>();

  constructor(deps: RoutineSchedulerDeps) {
    this.db = deps.db;
    this.deps = deps;
    this.now = deps.now ?? (() => Date.now());
    this.pollMs = Math.max(250, Math.floor(deps.pollMs ?? ROUTINE_POLL_MS));
  }

  /** Reconciles orphaned `'running'` runs from a prior process and starts the 15s unref'd timer. */
  start(): void {
    void this.recoverStaleRuns().catch(() => {});
    if (this.timer) return;
    this.timer = setInterval(() => {
      void this.tick().catch(() => {});
    }, this.pollMs);
    this.timer.unref();
  }

  /** Cleanly stops the periodic scheduler timer on host shutdown. */
  stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = undefined;
    }
  }

  // ---- Queries ----------------------------------------------------------------------------

  listRoutines(opts?: { includeArchived?: boolean; spaceId?: string }): RoutineRecord[] {
    const clauses: string[] = [];
    const params: (string | number)[] = [];
    if (!opts?.includeArchived) {
      clauses.push('archived_at IS NULL');
    }
    if (opts?.spaceId) {
      clauses.push('space_id = ?');
      params.push(opts.spaceId);
    }
    const where = clauses.length > 0 ? `WHERE ${clauses.join(' AND ')}` : '';
    const rows = this.db.sql
      .prepare(`SELECT * FROM routines ${where} ORDER BY enabled DESC, updated_at DESC`)
      .all(...params) as unknown as RoutineDbRow[];
    return rows.map(rowToRoutine);
  }

  listRoutinesWithRecentRuns(opts?: {
    includeArchived?: boolean;
    spaceId?: string;
    runsPerRoutine?: number;
  }): { routines: RoutineRecord[]; recentRuns: Record<string, RoutineRunRecord[]> } {
    const routines = this.listRoutines(opts);
    const limit = Math.max(1, Math.min(20, Math.floor(opts?.runsPerRoutine ?? 5)));
    const recentRuns: Record<string, RoutineRunRecord[]> = {};
    for (const r of routines) {
      recentRuns[r.id] = this.listRuns(r.id, limit);
    }
    return { routines, recentRuns };
  }

  getRoutine(id: string): RoutineRecord | undefined {
    const row = this.db.sql.prepare('SELECT * FROM routines WHERE id = ?').get(id) as RoutineDbRow | undefined;
    return row ? rowToRoutine(row) : undefined;
  }

  listRuns(routineId: string, limit = 20): RoutineRunRecord[] {
    const capped = Math.max(1, Math.min(100, Math.floor(limit)));
    const rows = this.db.sql
      .prepare('SELECT * FROM routine_runs WHERE routine_id = ? ORDER BY started_at DESC LIMIT ?')
      .all(routineId, capped) as unknown as RoutineRunDbRow[];
    return rows.map(rowToRun);
  }

  getRun(runId: string): RoutineRunRecord | undefined {
    const row = this.db.sql.prepare('SELECT * FROM routine_runs WHERE id = ?').get(runId) as RoutineRunDbRow | undefined;
    return row ? rowToRun(row) : undefined;
  }

  private getActiveRunForRoutine(routineId: string): RoutineRunRecord | undefined {
    const row = this.db.sql
      .prepare("SELECT * FROM routine_runs WHERE routine_id = ? AND status = 'running' ORDER BY started_at DESC LIMIT 1")
      .get(routineId) as RoutineRunDbRow | undefined;
    return row ? rowToRun(row) : undefined;
  }

  // ---- Mutations (Human + Agent Draft) ----------------------------------------------------

  private async validateCwd(rawCwd: unknown, context: { actor: string; callerSessionId?: string }): Promise<string> {
    if (typeof rawCwd !== 'string' || !rawCwd.trim()) {
      throw new DriveError(400, 'Choose a valid project folder (cwd) for this routine.');
    }
    const trimmed = rawCwd.trim();
    if (trimmed.includes('\0')) {
      throw new DriveError(400, 'Folder path contains invalid characters.');
    }
    if (!existsSync(trimmed)) {
      throw new DriveError(400, `Folder not found: ${trimmed}`);
    }
    let st;
    try {
      st = statSync(trimmed);
    } catch {
      throw new DriveError(400, `Folder is not accessible: ${trimmed}`);
    }
    if (!st.isDirectory()) {
      throw new DriveError(400, `Path is not a directory: ${trimmed}`);
    }
    const real = realpathSync(trimmed);
    if (this.deps.isAllowedCwd) {
      const ok = await this.deps.isAllowedCwd(real, context);
      if (!ok) {
        throw new DriveError(403, 'Folder must be inside an allowed Superspace workspace root.');
      }
    }
    return real;
  }

  /** Creates a Routine on behalf of an authenticated human (may arm `enabled: true` and `checkCommand`). */
  async createRoutine(req: CreateRoutineRequest, actor: string): Promise<RoutineRecord> {
    const spaceId =
      typeof req.spaceId === 'string' && /^[\w-]{1,64}$/.test(req.spaceId) ? req.spaceId : DEFAULT_SPACE_ID;
    const rawPrompt = typeof req.prompt === 'string' ? req.prompt.trim() : '';
    if (!rawPrompt) throw new DriveError(400, 'Prompt is required.');
    if (rawPrompt.length > MAX_ROUTINE_PROMPT_CHARS) {
      throw new DriveError(400, `Prompt must be ${MAX_ROUTINE_PROMPT_CHARS} characters or fewer.`);
    }

    const cwd = await this.validateCwd(req.cwd, { actor });
    const projectKey =
      typeof req.projectKey === 'string' && req.projectKey.trim()
        ? req.projectKey.trim()
        : resolveProjectKey(cwd);

    const backend = normalizeBackend(req.backend, 'claude');
    const profile = normalizeProfile(backend, req.profile);
    const model = req.model !== undefined ? sanitizeModelId(req.model, backend) : undefined;
    if (req.model !== undefined && req.model !== '' && !model) {
      throw new DriveError(400, `Invalid model identifier: ${String(req.model)}`);
    }

    const sessionMode = normalizeSessionMode(req.sessionMode, 'fresh_worktree');
    const now = this.now();
    const parsedSchedule = parseRoutineSchedule(req.scheduleText, now);
    if (!parsedSchedule.ok) {
      throw new DriveError(400, parsedSchedule.error);
    }

    const timezone = validateTimezone(req.timezone);
    const enabled = req.enabled === true;
    const skipWhenQuotaTight = req.skipWhenQuotaTight !== false;
    const checkCommand = sanitizeCheckCommand(req.checkCommand);
    const maxTurns = clampTurns(req.maxTurns, DEFAULT_ROUTINE_TURNS);
    const maxWallMs = clampWallMs(req.maxWallMs, DEFAULT_ROUTINE_WALL_MS);
    const title = deriveRoutineTitle(req.title, rawPrompt);
    const nextRunAt = enabled ? parsedSchedule.nextRunAt : null;

    const id = `rtn_${randomUUID().replace(/-/g, '').slice(0, 16)}`;
    this.db.sql
      .prepare(
        `INSERT INTO routines (
          id, space_id, title, prompt, cwd, project_key, backend, profile, model,
          session_mode, schedule_text, schedule_spec_json, timezone, enabled, drafted_by,
          skip_when_quota_tight, check_command, max_turns, max_wall_ms, rolling_session_id,
          next_run_at, revision, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?)`,
      )
      .run(
        id,
        spaceId,
        title,
        rawPrompt,
        cwd,
        projectKey || null,
        backend,
        profile ?? null,
        model ?? null,
        sessionMode,
        parsedSchedule.scheduleText,
        JSON.stringify(parsedSchedule.scheduleSpec),
        timezone,
        enabled ? 1 : 0,
        null,
        skipWhenQuotaTight ? 1 : 0,
        checkCommand ?? null,
        maxTurns,
        maxWallMs,
        null,
        nextRunAt,
        now,
        now,
      );

    const created = this.getRoutine(id)!;
    oplog('routine-created', { id, actor, enabled, backend, sessionMode });
    this.deps.onChange?.(id);
    return created;
  }

  /**
   * Drafts a Routine on behalf of an agent via MCP `draft_routine`.
   * Security invariants:
   * - ALWAYS persists with `enabled: false` and `draftedBy: 'agent:<sessionId>'`.
   * - Strictly rejects/strips `checkCommand` (agents can never author unattended host shell checks).
   * - Validates `cwd` inside allowed Superspace workspace roots.
   */
  async draftRoutine(
    callerSessionId: string,
    args: Record<string, unknown>,
    opts?: { defaultCwd?: string; defaultBackend?: BackendId; defaultProfile?: string },
  ): Promise<RoutineRecord> {
    if (args.checkCommand !== undefined && args.checkCommand !== null && String(args.checkCommand).trim() !== '') {
      throw new DriveError(
        403,
        'Agents cannot set checkCommand on drafted routines — only the human can add verification shell commands.',
      );
    }

    const rawPrompt = typeof args.prompt === 'string' ? args.prompt.trim() : '';
    if (!rawPrompt) throw new DriveError(400, 'prompt is required.');
    if (rawPrompt.length > MAX_ROUTINE_PROMPT_CHARS) {
      throw new DriveError(400, `prompt must be ${MAX_ROUTINE_PROMPT_CHARS} characters or fewer.`);
    }

    const rawSchedule = typeof args.schedule === 'string'
      ? args.schedule
      : typeof args.scheduleText === 'string'
        ? args.scheduleText
        : '';
    const now = this.now();
    const parsedSchedule = parseRoutineSchedule(rawSchedule, now);
    if (!parsedSchedule.ok) {
      throw new DriveError(400, parsedSchedule.error);
    }

    const candidateCwd =
      typeof args.cwd === 'string' && args.cwd.trim()
        ? args.cwd.trim()
        : typeof args.folder === 'string' && args.folder.trim()
          ? args.folder.trim()
          : (opts?.defaultCwd ?? '');
    const cwd = await this.validateCwd(candidateCwd, {
      actor: `agent:${callerSessionId}`,
      callerSessionId,
    });

    const projectKey = resolveProjectKey(cwd);
    const backend = normalizeBackend(args.backend, opts?.defaultBackend ?? 'claude');
    const profile = normalizeProfile(
      backend,
      typeof args.profile === 'string' ? args.profile : opts?.defaultProfile,
    );
    const model = typeof args.model === 'string' && args.model.trim() ? sanitizeModelId(args.model, backend) : undefined;
    const sessionMode = normalizeSessionMode(args.sessionMode, 'fresh_worktree');
    const timezone = validateTimezone(args.timezone);
    const skipWhenQuotaTight = args.skipWhenQuotaTight !== false;
    const maxTurns = clampTurns(args.maxTurns, DEFAULT_ROUTINE_TURNS);
    const maxWallMs = clampWallMs(args.maxWallMs, DEFAULT_ROUTINE_WALL_MS);
    const title = deriveRoutineTitle(args.title, rawPrompt);
    const spaceId =
      typeof args.spaceId === 'string' && /^[\w-]{1,64}$/.test(args.spaceId) ? args.spaceId : DEFAULT_SPACE_ID;

    const id = `rtn_${randomUUID().replace(/-/g, '').slice(0, 16)}`;
    const draftedBy = `agent:${callerSessionId}`;

    this.db.sql
      .prepare(
        `INSERT INTO routines (
          id, space_id, title, prompt, cwd, project_key, backend, profile, model,
          session_mode, schedule_text, schedule_spec_json, timezone, enabled, drafted_by,
          skip_when_quota_tight, check_command, max_turns, max_wall_ms, rolling_session_id,
          next_run_at, revision, created_at, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, NULL, ?, ?, NULL, NULL, 1, ?, ?)`,
      )
      .run(
        id,
        spaceId,
        title,
        rawPrompt,
        cwd,
        projectKey || null,
        backend,
        profile ?? null,
        model ?? null,
        sessionMode,
        parsedSchedule.scheduleText,
        JSON.stringify(parsedSchedule.scheduleSpec),
        timezone,
        draftedBy,
        skipWhenQuotaTight ? 1 : 0,
        maxTurns,
        maxWallMs,
        now,
        now,
      );

    const created = this.getRoutine(id)!;
    oplog('routine-drafted', { id, draftedBy, backend, sessionMode });
    this.deps.onChange?.(id);
    return created;
  }

  /** Updates a Routine on behalf of an authenticated human with optimistic concurrency (`expectedRevision`). */
  async updateRoutine(id: string, patch: UpdateRoutineRequest, actor: string): Promise<RoutineRecord> {
    const existing = this.getRoutine(id);
    if (!existing) throw new DriveError(404, `Routine not found: ${id}`);
    if (existing.archivedAt != null) {
      throw new DriveError(409, 'Archived routines cannot be edited.');
    }
    if (patch.expectedRevision !== undefined && patch.expectedRevision !== existing.revision) {
      throw new DriveError(
        409,
        `Routine revision conflict for ${id}: expected ${patch.expectedRevision}, current is ${existing.revision}.`,
      );
    }

    const now = this.now();
    let nextPrompt = existing.prompt;
    if (patch.prompt !== undefined) {
      const trimmed = patch.prompt.trim();
      if (!trimmed) throw new DriveError(400, 'Prompt cannot be empty.');
      if (trimmed.length > MAX_ROUTINE_PROMPT_CHARS) {
        throw new DriveError(400, `Prompt must be ${MAX_ROUTINE_PROMPT_CHARS} characters or fewer.`);
      }
      nextPrompt = trimmed;
    }

    const nextTitle =
      patch.title !== undefined ? deriveRoutineTitle(patch.title, nextPrompt) : existing.title;

    let nextCwd = existing.cwd;
    let nextProjectKey = existing.projectKey;
    if (patch.cwd !== undefined) {
      nextCwd = await this.validateCwd(patch.cwd, { actor });
      nextProjectKey = resolveProjectKey(nextCwd);
    }
    if (patch.projectKey !== undefined) {
      nextProjectKey = patch.projectKey === null ? undefined : patch.projectKey.trim() || undefined;
    }

    const nextBackend = patch.backend !== undefined ? normalizeBackend(patch.backend, existing.backend) : existing.backend;
    const rawProfile = patch.profile !== undefined ? (patch.profile ?? undefined) : existing.profile;
    const nextProfile = normalizeProfile(nextBackend, rawProfile);

    let nextModel = existing.model;
    if (patch.model !== undefined) {
      if (patch.model === null || patch.model === '') {
        nextModel = undefined;
      } else {
        const sanitized = sanitizeModelId(patch.model, nextBackend);
        if (!sanitized) throw new DriveError(400, `Invalid model identifier: ${String(patch.model)}`);
        nextModel = sanitized;
      }
    }

    const nextSessionMode =
      patch.sessionMode !== undefined
        ? normalizeSessionMode(patch.sessionMode, existing.sessionMode)
        : existing.sessionMode;

    let nextScheduleText = existing.scheduleText;
    let nextScheduleSpec = existing.scheduleSpec;
    let scheduleChanged = false;
    if (patch.scheduleText !== undefined) {
      const parsed = parseRoutineSchedule(patch.scheduleText, now);
      if (!parsed.ok) throw new DriveError(400, parsed.error);
      nextScheduleText = parsed.scheduleText;
      nextScheduleSpec = parsed.scheduleSpec;
      scheduleChanged = true;
    }

    const nextTimezone = patch.timezone !== undefined ? validateTimezone(patch.timezone) : existing.timezone;
    const nextEnabled = patch.enabled !== undefined ? patch.enabled === true : existing.enabled;
    const nextSkipQuota =
      patch.skipWhenQuotaTight !== undefined ? patch.skipWhenQuotaTight === true : existing.skipWhenQuotaTight;

    let nextCheckCommand = existing.checkCommand;
    if (patch.checkCommand !== undefined) {
      nextCheckCommand = patch.checkCommand === null ? undefined : sanitizeCheckCommand(patch.checkCommand);
    }

    const nextMaxTurns = patch.maxTurns !== undefined ? clampTurns(patch.maxTurns, existing.maxTurns) : existing.maxTurns;
    const nextMaxWallMs =
      patch.maxWallMs !== undefined ? clampWallMs(patch.maxWallMs, existing.maxWallMs) : existing.maxWallMs;

    const nextRollingSessionId =
      patch.rollingSessionId !== undefined
        ? patch.rollingSessionId === null
          ? undefined
          : patch.rollingSessionId.trim() || undefined
        : existing.rollingSessionId;

    let nextRunAt: number | null;
    if (!nextEnabled) {
      nextRunAt = null;
    } else if (!existing.enabled || scheduleChanged || existing.nextRunAt === undefined) {
      nextRunAt = computeNextRunAt(nextScheduleSpec, now);
    } else {
      nextRunAt = existing.nextRunAt;
    }

    // Clear draftedBy once human explicitly enables/arms the draft.
    const nextDraftedBy = nextEnabled ? null : (existing.draftedBy ?? null);

    const res = this.db.sql
      .prepare(
        `UPDATE routines SET
          title = ?,
          prompt = ?,
          cwd = ?,
          project_key = ?,
          backend = ?,
          profile = ?,
          model = ?,
          session_mode = ?,
          schedule_text = ?,
          schedule_spec_json = ?,
          timezone = ?,
          enabled = ?,
          drafted_by = ?,
          skip_when_quota_tight = ?,
          check_command = ?,
          max_turns = ?,
          max_wall_ms = ?,
          rolling_session_id = ?,
          next_run_at = ?,
          revision = revision + 1,
          updated_at = ?
        WHERE id = ? AND revision = ? AND archived_at IS NULL`,
      )
      .run(
        nextTitle,
        nextPrompt,
        nextCwd,
        nextProjectKey ?? null,
        nextBackend,
        nextProfile ?? null,
        nextModel ?? null,
        nextSessionMode,
        nextScheduleText,
        JSON.stringify(nextScheduleSpec),
        nextTimezone,
        nextEnabled ? 1 : 0,
        nextDraftedBy,
        nextSkipQuota ? 1 : 0,
        nextCheckCommand ?? null,
        nextMaxTurns,
        nextMaxWallMs,
        nextRollingSessionId ?? null,
        nextRunAt,
        now,
        id,
        existing.revision,
      );

    if (res.changes === 0) {
      throw new DriveError(409, `Routine revision conflict for ${id}.`);
    }

    const updated = this.getRoutine(id)!;
    oplog('routine-updated', { id, actor, enabled: updated.enabled, revision: updated.revision });
    this.deps.onChange?.(id);
    return updated;
  }

  /** Archives a Routine cleanly without deleting run history (optimistic `expectedRevision`). */
  archiveRoutine(id: string, opts?: { expectedRevision?: number; actor?: string }): RoutineRecord {
    const existing = this.getRoutine(id);
    if (!existing) throw new DriveError(404, `Routine not found: ${id}`);
    if (opts?.expectedRevision !== undefined && opts.expectedRevision !== existing.revision) {
      throw new DriveError(
        409,
        `Routine revision conflict for ${id}: expected ${opts.expectedRevision}, current is ${existing.revision}.`,
      );
    }
    if (existing.archivedAt != null) return existing;

    const now = this.now();
    const res = this.db.sql
      .prepare(
        `UPDATE routines
         SET enabled = 0, next_run_at = NULL, archived_at = ?, revision = revision + 1, updated_at = ?
         WHERE id = ? AND revision = ? AND archived_at IS NULL`,
      )
      .run(now, now, id, existing.revision);

    if (res.changes === 0) {
      throw new DriveError(409, `Routine revision conflict for ${id}.`);
    }

    const archived = this.getRoutine(id)!;
    oplog('routine-archived', { id, actor: opts?.actor ?? 'human' });
    this.deps.onChange?.(id);
    return archived;
  }

  // ---- Scheduler Tick, Recovery, Quota-Pace Guard & Execution -----------------------------

  /** Reconciles any `routine_runs` left in `'running'` after a host restart. */
  async recoverStaleRuns(): Promise<number> {
    const rows = this.db.sql
      .prepare("SELECT * FROM routine_runs WHERE status = 'running' ORDER BY started_at ASC")
      .all() as unknown as RoutineRunDbRow[];
    if (rows.length === 0) return 0;

    let reconciled = 0;
    const now = this.now();

    for (const raw of rows) {
      const run = rowToRun(raw);
      const goal = run.goalId ? this.deps.getGoal?.(run.goalId) : undefined;
      if (goal) {
        if (goal.status === 'active' || goal.status === 'verifying') {
          const sessionAlive = run.sessionId ? (this.deps.hasSession?.(run.sessionId) ?? true) : false;
          if (sessionAlive) continue;
        } else {
          await this.handleGoalTransition(goal);
          reconciled++;
          continue;
        }
      }

      const reason = 'Host restarted while routine run was in progress.';
      this.finishRun(run.id, run.routineId, {
        status: 'failed',
        finishedAt: now,
        reason,
        summary: reason,
        surfacedToNow: false,
      });
      reconciled++;
    }

    if (reconciled > 0) {
      oplog('routine-recovery', { reconciled });
      this.deps.onChange?.();
    }
    return reconciled;
  }

  /** Evaluates due routines once; safe under re-entrancy and host sleep/wake cycles. */
  async tick(): Promise<number> {
    if (this.ticking) return 0;
    this.ticking = true;
    let processed = 0;
    try {
      const now = this.now();
      const dueRows = this.db.sql
        .prepare(
          `SELECT * FROM routines
           WHERE enabled = 1 AND archived_at IS NULL AND next_run_at IS NOT NULL AND next_run_at <= ?
           ORDER BY next_run_at ASC`,
        )
        .all(now) as unknown as RoutineDbRow[];

      for (const row of dueRows) {
        const routine = rowToRoutine(row);
        if (routine.nextRunAt === undefined) continue;
        const lagMs = now - routine.nextRunAt;
        const nextSlot = computeNextRunAt(routine.scheduleSpec, now);

        // Advance `next_run_at` immediately so slow launches or subsequent ticks never storm-fire.
        this.db.sql
          .prepare('UPDATE routines SET next_run_at = ?, updated_at = ? WHERE id = ? AND enabled = 1 AND archived_at IS NULL')
          .run(nextSlot, now, routine.id);

        if (lagMs > ROUTINE_CATCHUP_WINDOW_MS) {
          oplog('routine-stale-skip', { id: routine.id, lagMs, nextRunAt: nextSlot });
          this.deps.onChange?.(routine.id);
          processed++;
          continue;
        }

        const trigger: RoutineRunTrigger = lagMs > ROUTINE_CATCHUP_LAG_THRESHOLD_MS ? 'catchup' : 'schedule';
        const fresh = this.getRoutine(routine.id) ?? routine;
        await this.dispatchRun(fresh, trigger, { ignoreQuotaPace: false, forceExhausted: false });
        processed++;
      }
    } finally {
      this.ticking = false;
    }
    return processed;
  }

  /** Manually triggers a Routine run (`POST /api/routines/:id/run`). */
  async runNow(
    id: string,
    opts?: { ignoreQuotaPace?: boolean; forceExhausted?: boolean; actor?: string },
  ): Promise<{ routine: RoutineRecord; run: RoutineRunRecord }> {
    const routine = this.getRoutine(id);
    if (!routine) throw new DriveError(404, `Routine not found: ${id}`);
    if (routine.archivedAt != null) {
      throw new DriveError(409, 'Archived routines cannot be run.');
    }
    return this.dispatchRun(routine, 'manual', {
      ignoreQuotaPace: opts?.ignoreQuotaPace === true,
      forceExhausted: opts?.forceExhausted === true,
    });
  }

  private recordImmediateRun(
    routineId: string,
    trigger: RoutineRunTrigger,
    status: RoutineRunStatus,
    details: { reason?: string; summary?: string },
  ): { routine: RoutineRecord; run: RoutineRunRecord } {
    const now = this.now();
    const runId = `rrun_${randomUUID().replace(/-/g, '').slice(0, 16)}`;
    const reason = details.reason ? details.reason.slice(0, MAX_ROUTINE_REASON_CHARS) : null;
    const summary = (details.summary ?? details.reason)?.slice(0, MAX_ROUTINE_SUMMARY_CHARS) ?? null;

    this.db.sql
      .prepare(
        `INSERT INTO routine_runs (
          id, routine_id, trigger, status, started_at, finished_at, summary, reason, surfaced_to_now
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0)`,
      )
      .run(runId, routineId, trigger, status, now, now, summary, reason);

    this.db.sql
      .prepare(
        `UPDATE routines
         SET last_run_at = ?, last_run_id = ?, last_run_status = ?, last_summary = ?, updated_at = ?
         WHERE id = ?`,
      )
      .run(now, runId, status, summary, now, routineId);

    this.deps.onChange?.(routineId);
    return {
      routine: this.getRoutine(routineId)!,
      run: this.getRun(runId)!,
    };
  }

  private async dispatchRun(
    routine: RoutineRecord,
    trigger: RoutineRunTrigger,
    opts: { ignoreQuotaPace: boolean; forceExhausted: boolean },
  ): Promise<{ routine: RoutineRecord; run: RoutineRunRecord }> {
    // 1. Overlap guard (in-flight lock + DB active run check).
    if (this.inFlightRoutines.has(routine.id) || this.getActiveRunForRoutine(routine.id)) {
      oplog('routine-skipped-overlap', { id: routine.id, trigger });
      return this.recordImmediateRun(routine.id, trigger, 'skipped_overlap', {
        reason: 'Previous run is still in progress.',
      });
    }

    // 2. Rolling session busy check (never interrupt the user typing or an active turn).
    if (
      routine.sessionMode === 'rolling_session' &&
      routine.rollingSessionId &&
      this.deps.isSessionBusy?.(routine.rollingSessionId)
    ) {
      oplog('routine-skipped-rolling-busy', { id: routine.id, sessionId: routine.rollingSessionId, trigger });
      return this.recordImmediateRun(routine.id, trigger, 'skipped_overlap', {
        reason: 'Rolling session is currently busy.',
      });
    }

    // 3. Quota-Pace Guard (checks evaluateGoalQuotaPace for backend + profile).
    const now = this.now();
    const quota = this.deps.quotaProvider?.(routine.backend, routine.profile);
    const paceEval = evaluateGoalQuotaPace(quota, now);

    if (paceEval.exhausted && !opts.forceExhausted) {
      const reason = paceEval.reason ?? 'Quota limit reached — deferred until reset.';
      oplog('routine-deferred-quota', { id: routine.id, trigger, exhausted: true, reason });
      return this.recordImmediateRun(routine.id, trigger, 'deferred_quota', { reason });
    }

    if (paceEval.warning && routine.skipWhenQuotaTight && !opts.ignoreQuotaPace) {
      const reason = paceEval.warning;
      oplog('routine-deferred-quota', { id: routine.id, trigger, exhausted: false, reason });
      return this.recordImmediateRun(routine.id, trigger, 'deferred_quota', { reason });
    }

    // 4. Reserve a durable `'running'` row before launching async work.
    this.inFlightRoutines.add(routine.id);
    const runId = `rrun_${randomUUID().replace(/-/g, '').slice(0, 16)}`;
    this.db.sql
      .prepare(
        `INSERT INTO routine_runs (id, routine_id, trigger, status, started_at)
         VALUES (?, ?, ?, 'running', ?)`,
      )
      .run(runId, routine.id, trigger, now);

    this.db.sql
      .prepare(
        `UPDATE routines
         SET last_run_at = ?, last_run_id = ?, last_run_status = 'running', updated_at = ?
         WHERE id = ?`,
      )
      .run(now, runId, now, routine.id);
    this.deps.onChange?.(routine.id);

    try {
      const launched = await this.deps.launchRun({ routine, runId, trigger });
      this.db.sql
        .prepare(
          `UPDATE routine_runs
           SET session_id = ?, goal_id = ?, work_id = ?, worktree_path = ?
           WHERE id = ?`,
        )
        .run(
          launched.sessionId,
          launched.goalId,
          launched.workId ?? null,
          launched.worktreePath ?? null,
          runId,
        );

      if (routine.sessionMode === 'rolling_session' && launched.sessionId !== routine.rollingSessionId) {
        this.db.sql
          .prepare('UPDATE routines SET rolling_session_id = ?, updated_at = ? WHERE id = ?')
          .run(launched.sessionId, this.now(), routine.id);
      }

      oplog('routine-dispatched', {
        id: routine.id,
        runId,
        trigger,
        sessionId: launched.sessionId,
        goalId: launched.goalId,
        workId: launched.workId,
      });
      this.deps.onChange?.(routine.id);
      return {
        routine: this.getRoutine(routine.id)!,
        run: this.getRun(runId)!,
      };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.finishRun(runId, routine.id, {
        status: 'failed',
        finishedAt: this.now(),
        reason: msg,
        summary: msg,
        surfacedToNow: false,
      });
      oplog('routine-dispatch-failed', { id: routine.id, runId, error: msg });
      this.deps.onChange?.(routine.id);
      return {
        routine: this.getRoutine(routine.id)!,
        run: this.getRun(runId)!,
      };
    } finally {
      this.inFlightRoutines.delete(routine.id);
    }
  }

  private finishRun(
    runId: string,
    routineId: string,
    update: {
      status: RoutineRunStatus;
      finishedAt: number;
      summary?: string;
      reason?: string;
      hasChanges?: boolean;
      surfacedToNow?: boolean;
    },
  ): void {
    const summary = update.summary ? update.summary.slice(0, MAX_ROUTINE_SUMMARY_CHARS) : null;
    const reason = update.reason ? update.reason.slice(0, MAX_ROUTINE_REASON_CHARS) : null;
    this.db.sql
      .prepare(
        `UPDATE routine_runs
         SET status = ?, finished_at = ?, summary = ?, reason = ?, has_changes = ?, surfaced_to_now = ?
         WHERE id = ?`,
      )
      .run(
        update.status,
        update.finishedAt,
        summary,
        reason,
        update.hasChanges === undefined ? null : update.hasChanges ? 1 : 0,
        update.surfacedToNow === undefined ? null : update.surfacedToNow ? 1 : 0,
        runId,
      );

    this.db.sql
      .prepare(
        `UPDATE routines
         SET last_run_status = ?, last_summary = COALESCE(?, last_summary), updated_at = ?
         WHERE id = ?`,
      )
      .run(update.status, summary ?? reason, update.finishedAt, routineId);
  }

  /**
   * Quiet-by-default ADHD surfacing hook called when `GoalEngine` transitions a Goal's status.
   * - `met` + `hasChanges === true` -> `'surfaced'`, `surfacedToNow: true`, WorkItem stays in `Tasks → Now`.
   * - `met` + `hasChanges === false` -> `'completed_quiet'`, `surfacedToNow: false`, auto-archives WorkItem!
   * - `needs_human` | `paused` | `exhausted` -> `'needs_human'`, `surfacedToNow: true`, WorkItem stays in `Tasks → Now`.
   * - `stopped` -> `'cancelled'`, `surfacedToNow: false`.
   */
  async handleGoalTransition(goal: GoalRecord): Promise<RoutineRunRecord | undefined> {
    if (goal.status === 'active' || goal.status === 'verifying') return undefined;

    const raw = this.db.sql
      .prepare("SELECT * FROM routine_runs WHERE goal_id = ? AND status = 'running' ORDER BY started_at DESC LIMIT 1")
      .get(goal.id) as RoutineRunDbRow | undefined;
    if (!raw) return undefined;

    const run = rowToRun(raw);
    const routine = this.getRoutine(run.routineId);
    if (!routine) return undefined;

    const now = this.now();

    if (goal.status === 'met') {
      let hasChanges = false;
      try {
        hasChanges = await this.deps.detectChanges({ routine, run, goal });
      } catch {
        // Conservative fallback: if change inspection fails, surface rather than hiding potential work.
        hasChanges = true;
      }

      if (hasChanges) {
        const summary = goal.summary?.trim() || 'Completed with changes ready for review.';
        this.finishRun(run.id, routine.id, {
          status: 'surfaced',
          finishedAt: now,
          summary,
          hasChanges: true,
          surfacedToNow: true,
        });
        oplog('routine-run-surfaced', { routineId: routine.id, runId: run.id, goalId: goal.id });
      } else {
        const summary = goal.summary?.trim() || 'Completed quietly with no code changes.';
        this.finishRun(run.id, routine.id, {
          status: 'completed_quiet',
          finishedAt: now,
          summary,
          hasChanges: false,
          surfacedToNow: false,
        });
        if (run.workId) {
          try {
            this.deps.archiveWorkItem(run.workId, `routine:${routine.id}`);
          } catch {
            // Best-effort archive if WorkItem was already archived or modified.
          }
        }
        oplog('routine-run-quiet', { routineId: routine.id, runId: run.id, goalId: goal.id, archivedWorkId: run.workId });
      }

      this.deps.onChange?.(routine.id);
      return this.getRun(run.id);
    }

    if (goal.status === 'needs_human' || goal.status === 'paused' || goal.status === 'exhausted') {
      const reason =
        goal.pauseReason?.trim() ||
        (goal.status === 'exhausted' ? 'Routine reached its turn budget.' : 'Routine needs your input.');
      const summary = goal.summary?.trim() || reason;
      this.finishRun(run.id, routine.id, {
        status: 'needs_human',
        finishedAt: now,
        summary,
        reason,
        surfacedToNow: true,
      });
      oplog('routine-run-needs-human', { routineId: routine.id, runId: run.id, goalId: goal.id, goalStatus: goal.status });
      this.deps.onChange?.(routine.id);
      return this.getRun(run.id);
    }

    if (goal.status === 'stopped') {
      const reason = goal.pauseReason?.trim() || 'Stopped.';
      this.finishRun(run.id, routine.id, {
        status: 'cancelled',
        finishedAt: now,
        summary: goal.summary?.trim() || reason,
        reason,
        surfacedToNow: false,
      });
      oplog('routine-run-cancelled', { routineId: routine.id, runId: run.id, goalId: goal.id });
      this.deps.onChange?.(routine.id);
      return this.getRun(run.id);
    }

    return undefined;
  }
}

// ---- Reusable HTTP Route Dispatcher for `/api/routines*` ----------------------------------

export interface RoutineHttpRouteResult {
  status: number;
  body: unknown;
}

/**
 * Pure REST dispatcher for `/api/routines*` used by `server/main.ts` (behind authenticated human
 * pairing-key guard) and exercised directly in integration tests.
 */
export async function dispatchRoutinesHttp(input: {
  scheduler: RoutineScheduler;
  method: string;
  parts: string[];
  searchParams: URLSearchParams;
  body?: Record<string, unknown>;
  actor: string;
}): Promise<RoutineHttpRouteResult | undefined> {
  const { scheduler, method, parts, searchParams, body, actor } = input;
  if (parts[1] !== 'routines') return undefined;

  // GET /api/routines?includeArchived=0
  if (method === 'GET' && parts.length === 2) {
    const includeArchived =
      searchParams.get('includeArchived') === '1' || searchParams.get('includeArchived') === 'true';
    const spaceId = searchParams.get('space') ?? undefined;
    if (spaceId && !/^[\w-]{1,64}$/.test(spaceId)) {
      return { status: 404, body: { error: 'Not found' } };
    }
    const { routines, recentRuns } = scheduler.listRoutinesWithRecentRuns({
      includeArchived,
      ...(spaceId ? { spaceId } : {}),
      runsPerRoutine: 5,
    });
    return { status: 200, body: { routines, recentRuns } };
  }

  // GET /api/routines/:id/runs?limit=20
  if (method === 'GET' && parts.length === 4 && parts[3] === 'runs') {
    let routineId = '';
    try {
      routineId = decodeURIComponent(parts[2] ?? '');
    } catch {
      return { status: 400, body: { error: 'Invalid routine id' } };
    }
    if (!SAFE_ROUTINE_ID_RE.test(routineId)) return { status: 404, body: { error: 'Routine not found' } };
    if (!scheduler.getRoutine(routineId)) return { status: 404, body: { error: 'Routine not found' } };
    const rawLimit = Number(searchParams.get('limit'));
    const limit = Number.isFinite(rawLimit) && rawLimit > 0 ? Math.min(100, Math.floor(rawLimit)) : 20;
    return { status: 200, body: { runs: scheduler.listRuns(routineId, limit) } };
  }

  // POST /api/routines/parse-schedule
  if (method === 'POST' && parts.length === 3 && parts[2] === 'parse-schedule') {
    const text = typeof body?.text === 'string' ? body.text : '';
    const result = parseRoutineSchedule(text);
    return { status: 200, body: result };
  }

  // POST /api/routines
  if (method === 'POST' && parts.length === 2) {
    const reqPayload: CreateRoutineRequest = {
      ...(typeof body?.spaceId === 'string' ? { spaceId: body.spaceId } : {}),
      ...(typeof body?.title === 'string' ? { title: body.title } : {}),
      prompt: typeof body?.prompt === 'string' ? body.prompt : '',
      cwd: typeof body?.cwd === 'string' ? body.cwd : '',
      ...(typeof body?.projectKey === 'string' ? { projectKey: body.projectKey } : {}),
      ...(typeof body?.backend === 'string' ? { backend: body.backend as BackendId } : {}),
      ...(typeof body?.profile === 'string' ? { profile: body.profile } : {}),
      ...(typeof body?.model === 'string' ? { model: body.model } : {}),
      ...(typeof body?.sessionMode === 'string' ? { sessionMode: body.sessionMode as RoutineSessionMode } : {}),
      scheduleText: typeof body?.scheduleText === 'string' ? body.scheduleText : '',
      ...(typeof body?.timezone === 'string' ? { timezone: body.timezone } : {}),
      ...(typeof body?.enabled === 'boolean' ? { enabled: body.enabled } : {}),
      ...(typeof body?.skipWhenQuotaTight === 'boolean' ? { skipWhenQuotaTight: body.skipWhenQuotaTight } : {}),
      ...(typeof body?.checkCommand === 'string' ? { checkCommand: body.checkCommand } : {}),
      ...(typeof body?.maxTurns === 'number' ? { maxTurns: body.maxTurns } : {}),
      ...(typeof body?.maxWallMs === 'number' ? { maxWallMs: body.maxWallMs } : {}),
    };
    const routine = await scheduler.createRoutine(reqPayload, actor);
    return { status: 200, body: { routine } };
  }

  // Decode `:id` for PATCH /api/routines/:id, POST /api/routines/:id/run, POST /api/routines/:id/archive
  if (parts[2]) {
    let routineId = '';
    try {
      routineId = decodeURIComponent(parts[2]);
    } catch {
      return { status: 400, body: { error: 'Invalid routine id' } };
    }
    if (!SAFE_ROUTINE_ID_RE.test(routineId)) return { status: 404, body: { error: 'Routine not found' } };

    // PATCH /api/routines/:id
    if (method === 'PATCH' && parts.length === 3) {
      const rawExpected = body?.expectedRevision ?? body?.revision;
      if (rawExpected !== undefined && (typeof rawExpected !== 'number' || !Number.isInteger(rawExpected))) {
        throw new DriveError(400, 'expectedRevision must be an integer.');
      }
      const patch: UpdateRoutineRequest = {
        ...(body?.title !== undefined ? { title: typeof body.title === 'string' ? body.title : '' } : {}),
        ...(body?.prompt !== undefined ? { prompt: typeof body.prompt === 'string' ? body.prompt : '' } : {}),
        ...(body?.cwd !== undefined ? { cwd: typeof body.cwd === 'string' ? body.cwd : '' } : {}),
        ...(body?.projectKey !== undefined
          ? { projectKey: body.projectKey === null ? null : String(body.projectKey) }
          : {}),
        ...(body?.backend !== undefined ? { backend: body.backend as BackendId } : {}),
        ...(body?.profile !== undefined ? { profile: body.profile === null ? null : String(body.profile) } : {}),
        ...(body?.model !== undefined ? { model: body.model === null ? null : String(body.model) } : {}),
        ...(body?.sessionMode !== undefined ? { sessionMode: body.sessionMode as RoutineSessionMode } : {}),
        ...(body?.scheduleText !== undefined
          ? { scheduleText: typeof body.scheduleText === 'string' ? body.scheduleText : '' }
          : {}),
        ...(body?.timezone !== undefined ? { timezone: typeof body.timezone === 'string' ? body.timezone : '' } : {}),
        ...(body?.enabled !== undefined ? { enabled: body.enabled === true } : {}),
        ...(body?.skipWhenQuotaTight !== undefined
          ? { skipWhenQuotaTight: body.skipWhenQuotaTight === true }
          : {}),
        ...(body?.checkCommand !== undefined
          ? {
              checkCommand:
                body.checkCommand === null
                  ? null
                  : typeof body.checkCommand === 'string'
                    ? body.checkCommand
                    : (() => {
                        throw new DriveError(400, 'Verification command must be a string or null.');
                      })(),
            }
          : {}),
        ...(body?.maxTurns !== undefined ? { maxTurns: body.maxTurns as number } : {}),
        ...(body?.maxWallMs !== undefined ? { maxWallMs: body.maxWallMs as number } : {}),
        ...(body?.rollingSessionId !== undefined
          ? { rollingSessionId: body.rollingSessionId === null ? null : String(body.rollingSessionId) }
          : {}),
        ...(rawExpected !== undefined ? { expectedRevision: rawExpected } : {}),
      };
      const routine = await scheduler.updateRoutine(routineId, patch, actor);
      return { status: 200, body: { routine } };
    }

    // POST /api/routines/:id/run
    if (method === 'POST' && parts.length === 4 && parts[3] === 'run') {
      const ignoreQuotaPace = body?.ignoreQuotaPace === true;
      const forceExhausted = body?.forceExhausted === true;
      const result = await scheduler.runNow(routineId, { ignoreQuotaPace, forceExhausted, actor });
      return { status: 200, body: result };
    }

    // POST /api/routines/:id/archive
    if (method === 'POST' && parts.length === 4 && parts[3] === 'archive') {
      const rawExpected = body?.expectedRevision ?? body?.revision;
      if (rawExpected !== undefined && (typeof rawExpected !== 'number' || !Number.isInteger(rawExpected))) {
        throw new DriveError(400, 'expectedRevision must be an integer.');
      }
      const routine = scheduler.archiveRoutine(routineId, {
        ...(rawExpected !== undefined ? { expectedRevision: rawExpected } : {}),
        actor,
      });
      return { status: 200, body: { routine } };
    }
  }

  return undefined;
}
