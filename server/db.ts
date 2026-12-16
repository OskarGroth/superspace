// Superspace's local database (SQLite through node:sqlite, in its state folder). It never
// leaves Oskar's devices.
//
// Two kinds of tables:
// - Superspace's own data (the archive, and later names, profiles, tasks, views): migrated
//   step by step and never dropped. A failed step stops the host rather than lose any of it.
// - An index over the agents' sessions (for now: what each transcript's head and tail say),
//   rebuildable at any time from the agents' own files, which stay the truth for
//   conversations and are never written. A new index version simply rebuilds it.

import { DatabaseSync } from 'node:sqlite';
import { existsSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

/** Steps for Superspace's own data, in order; PRAGMA user_version counts those applied. */
const DATA_MIGRATIONS: string[] = [
  `CREATE TABLE archived (session_id TEXT PRIMARY KEY, at INTEGER NOT NULL, by TEXT NOT NULL)`,
  `
    CREATE TABLE agent_mail (
      id TEXT PRIMARY KEY,
      from_session TEXT NOT NULL,
      to_session TEXT NOT NULL,
      kind TEXT NOT NULL,
      event TEXT,
      title TEXT,
      body TEXT NOT NULL,
      at INTEGER NOT NULL,
      state TEXT NOT NULL,
      cid TEXT,
      sent_at INTEGER
    );
    CREATE INDEX agent_mail_to_state ON agent_mail (to_session, state);
    CREATE TABLE agent_watches (
      watcher TEXT NOT NULL,
      target TEXT NOT NULL,
      since INTEGER NOT NULL,
      cid TEXT,
      PRIMARY KEY (watcher, target)
    );
    CREATE TABLE agent_seen (
      session_id TEXT PRIMARY KEY,
      turn_at INTEGER,
      needs TEXT
    );
    CREATE TABLE agent_sends (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      from_session TEXT NOT NULL,
      to_session TEXT NOT NULL,
      at INTEGER NOT NULL
    );
    CREATE TABLE agent_answers (
      call_key TEXT PRIMARY KEY,
      answer_json TEXT NOT NULL,
      at INTEGER NOT NULL
    );
    CREATE TABLE agent_wakes (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      to_session TEXT NOT NULL,
      at INTEGER NOT NULL,
      cid TEXT UNIQUE
    );
    CREATE TABLE agent_notes (
      session_id TEXT PRIMARY KEY,
      text TEXT NOT NULL,
      at INTEGER NOT NULL
    );
    CREATE TABLE agent_oskar (
      session_id TEXT PRIMARY KEY,
      at INTEGER NOT NULL
    );
  `,
  `CREATE TABLE IF NOT EXISTS agent_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
  `
    CREATE TABLE spaces (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE artifacts (
      id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      title TEXT NOT NULL,
      session_id TEXT,
      content TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE placements (
      id TEXT PRIMARY KEY,
      space_id TEXT NOT NULL,
      artifact_id TEXT NOT NULL,
      x REAL NOT NULL,
      y REAL NOT NULL,
      w REAL NOT NULL,
      h REAL NOT NULL,
      z INTEGER NOT NULL DEFAULT 0,
      pinned INTEGER NOT NULL DEFAULT 0,
      collapsed INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL,
      UNIQUE (space_id, artifact_id)
    );
    CREATE INDEX placements_space ON placements (space_id);
    CREATE TABLE space_edges (
      id TEXT PRIMARY KEY,
      space_id TEXT NOT NULL,
      from_id TEXT NOT NULL,
      to_id TEXT NOT NULL,
      relation TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      UNIQUE (space_id, from_id, to_id, relation)
    );
    CREATE INDEX space_edges_space ON space_edges (space_id);
    CREATE TABLE space_dismissed (
      space_id TEXT NOT NULL,
      artifact_id TEXT NOT NULL,
      at INTEGER NOT NULL,
      PRIMARY KEY (space_id, artifact_id)
    );
    CREATE TABLE IF NOT EXISTS artifact_calls (
      call_key TEXT PRIMARY KEY,
      caller TEXT NOT NULL,
      space_id TEXT NOT NULL,
      artifact_id TEXT NOT NULL,
      bytes INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS artifact_calls_caller ON artifact_calls (caller);
  `,
  `
    CREATE TABLE IF NOT EXISTS artifact_calls (
      call_key TEXT PRIMARY KEY,
      caller TEXT NOT NULL,
      space_id TEXT NOT NULL,
      artifact_id TEXT NOT NULL,
      bytes INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS artifact_calls_caller ON artifact_calls (caller);
  `,
  `
    DELETE FROM artifacts
    WHERE kind != 'thread'
      AND id NOT IN (SELECT DISTINCT artifact_id FROM placements);
    DELETE FROM space_edges
    WHERE from_id NOT IN (SELECT id FROM artifacts)
       OR to_id NOT IN (SELECT id FROM artifacts);
    DELETE FROM space_dismissed
    WHERE artifact_id NOT IN (SELECT id FROM artifacts);
  `,
  `
    ALTER TABLE artifacts ADD COLUMN review_state TEXT;
    ALTER TABLE artifacts ADD COLUMN request_feedback INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE artifacts ADD COLUMN review_note TEXT;
  `,
  `
    ALTER TABLE artifacts ADD COLUMN review_client_id TEXT;
    ALTER TABLE artifacts ADD COLUMN review_delivered INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE artifacts ADD COLUMN review_message TEXT;
  `,
  `
    ALTER TABLE artifacts ADD COLUMN interactive INTEGER NOT NULL DEFAULT 0;
  `,
  `
    CREATE TABLE mission_tasks (
      id TEXT PRIMARY KEY,
      space_id TEXT NOT NULL,
      title TEXT NOT NULL,
      description TEXT,
      status TEXT NOT NULL DEFAULT 'pending',
      owner_session TEXT,
      creator_session TEXT,
      cohort_id TEXT,
      depends_on_json TEXT NOT NULL DEFAULT '[]',
      outcome_artifact_id TEXT,
      outcome_note TEXT,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE INDEX mission_tasks_space ON mission_tasks (space_id, status);
    CREATE INDEX mission_tasks_owner ON mission_tasks (owner_session);

    CREATE TABLE mission_cohorts (
      cohort_id TEXT NOT NULL,
      parent_session TEXT NOT NULL,
      child_session TEXT NOT NULL,
      settled INTEGER NOT NULL DEFAULT 0,
      settled_at INTEGER,
      summary TEXT,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (cohort_id, child_session)
    );
    CREATE INDEX mission_cohorts_child ON mission_cohorts (child_session);
    CREATE INDEX mission_cohorts_parent ON mission_cohorts (parent_session);

    CREATE TABLE thread_segments (
      thread_id TEXT NOT NULL,
      seq INTEGER NOT NULL,
      session_id TEXT NOT NULL,
      backend TEXT NOT NULL,
      profile TEXT,
      model TEXT,
      effort TEXT,
      handoff_mode TEXT NOT NULL DEFAULT 'initial',
      started_at INTEGER NOT NULL,
      last_seen_at INTEGER NOT NULL,
      last_seen_entry_count INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (thread_id, seq)
    );
    CREATE INDEX thread_segments_session ON thread_segments (session_id);

    CREATE TABLE thread_active (
      thread_id TEXT PRIMARY KEY,
      active_session_id TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );
  `,
  `
    CREATE TABLE widgets (
      id TEXT PRIMARY KEY,
      space_id TEXT NOT NULL,
      name TEXT NOT NULL,
      description TEXT,
      scopes_json TEXT NOT NULL DEFAULT '[]',
      html TEXT NOT NULL,
      prev_html TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      enabled INTEGER NOT NULL DEFAULT 0,
      creator_session TEXT,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE INDEX widgets_space ON widgets (space_id, enabled);
  `,
  `
    CREATE TABLE workspace_specs (
      space_id TEXT PRIMARY KEY,
      revision INTEGER NOT NULL DEFAULT 0,
      spec_json TEXT NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE TABLE workspace_spec_history (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      space_id TEXT NOT NULL,
      revision INTEGER NOT NULL,
      spec_json TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX workspace_spec_history_space ON workspace_spec_history (space_id, id DESC);
  `,
  `
    CREATE TABLE review_requests (
      client_id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      sig TEXT NOT NULL,
      result_json TEXT,
      brief TEXT,
      title TEXT,
      delivery_attempt INTEGER NOT NULL DEFAULT 0,
      delivered INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    );
  `,
  `
    CREATE TABLE quota_observations (
      backend TEXT NOT NULL,
      profile TEXT NOT NULL DEFAULT '',
      data TEXT,
      updated_at INTEGER NOT NULL,
      watermark INTEGER NOT NULL DEFAULT 0,
      window_watermarks TEXT,
      PRIMARY KEY (backend, profile)
    );
  `,
  `
    CREATE TABLE mission_cohort_meta (
      cohort_id TEXT PRIMARY KEY,
      parent_session TEXT NOT NULL,
      expected_count INTEGER NOT NULL DEFAULT 1,
      failed_count INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    );
    CREATE TABLE goals (
      id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      space_id TEXT NOT NULL,
      objective TEXT NOT NULL,
      verification TEXT NOT NULL DEFAULT '',
      constraints TEXT NOT NULL DEFAULT '',
      status TEXT NOT NULL DEFAULT 'active',
      max_turns INTEGER NOT NULL DEFAULT 10,
      turns_used INTEGER NOT NULL DEFAULT 0,
      max_wall_ms INTEGER NOT NULL DEFAULT 3600000,
      verify_backend TEXT,
      verify_profile TEXT,
      verify_rounds_used INTEGER NOT NULL DEFAULT 0,
      max_verify_rounds INTEGER NOT NULL DEFAULT 2,
      active_audit_session_id TEXT,
      last_progress_digest TEXT,
      stagnant_turns INTEGER NOT NULL DEFAULT 0,
      pending_dispatch_cid TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      summary TEXT,
      pause_reason TEXT,
      created_by TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      completed_at INTEGER
    );
    CREATE INDEX goals_session ON goals (session_id, status);
    CREATE TABLE goal_audits (
      id TEXT PRIMARY KEY,
      goal_id TEXT NOT NULL,
      round INTEGER NOT NULL,
      auditor_session_id TEXT NOT NULL,
      backend TEXT NOT NULL,
      status TEXT NOT NULL,
      verdict_excerpt TEXT,
      created_at INTEGER NOT NULL,
      settled_at INTEGER
    );
    CREATE INDEX goal_audits_goal ON goal_audits (goal_id, round);
    CREATE INDEX goal_audits_session ON goal_audits (auditor_session_id);
    CREATE TABLE goal_requests (
      client_id TEXT PRIMARY KEY,
      sig TEXT NOT NULL,
      goal_id TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
  `,
  `
    CREATE TABLE IF NOT EXISTS artifact_revisions (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      artifact_id TEXT NOT NULL,
      revision INTEGER NOT NULL,
      title TEXT NOT NULL,
      content TEXT,
      interactive INTEGER NOT NULL DEFAULT 0,
      edited_by TEXT,
      created_at INTEGER NOT NULL,
      UNIQUE (artifact_id, revision)
    );
    CREATE INDEX IF NOT EXISTS artifact_revisions_art ON artifact_revisions (artifact_id, revision DESC);
  `,
  // 15: Turn-linked agent-authored spoken briefs (pure presentation data; host-owned lifecycle).
  `
    CREATE TABLE IF NOT EXISTS turn_briefs (
      id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      turn_key TEXT NOT NULL,
      text TEXT NOT NULL,
      voice_requested INTEGER NOT NULL DEFAULT 0,
      target_device_id TEXT,
      input_client_id TEXT,
      reply_digest TEXT,
      turn_started_at INTEGER,
      turn_at INTEGER,
      created_at INTEGER NOT NULL,
      UNIQUE (session_id, turn_key)
    );
    CREATE INDEX IF NOT EXISTS turn_briefs_session ON turn_briefs (session_id, created_at DESC);

    CREATE TABLE IF NOT EXISTS brief_calls (
      call_key TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      turn_key TEXT NOT NULL,
      text TEXT NOT NULL,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS brief_calls_turn ON brief_calls (session_id, turn_key);

    CREATE TABLE IF NOT EXISTS brief_drafts (
      session_id TEXT PRIMARY KEY,
      turn_key TEXT NOT NULL,
      draft_text TEXT,
      replacements INTEGER NOT NULL DEFAULT 0,
      interrupted INTEGER NOT NULL DEFAULT 0,
      input_client_id TEXT,
      device_id TEXT,
      voice_requested INTEGER NOT NULL DEFAULT 0,
      updated_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS brief_input_queue (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      session_id TEXT NOT NULL,
      input_client_id TEXT,
      device_id TEXT,
      voice_requested INTEGER NOT NULL DEFAULT 0,
      created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS brief_input_queue_session ON brief_input_queue (session_id, seq ASC);

    CREATE TABLE IF NOT EXISTS brief_seen_inputs (
      session_id TEXT NOT NULL,
      input_client_id TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (session_id, input_client_id)
    );
  `,
  `
    ALTER TABLE agent_mail ADD COLUMN dedupe_key TEXT;
    ALTER TABLE agent_seen ADD COLUMN brief_confirmed INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE mission_cohort_meta ADD COLUMN settled_notified INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE mission_cohorts ADD COLUMN attempt_key TEXT;
    ALTER TABLE goals ADD COLUMN allow_exited_resume INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE goals ADD COLUMN pending_dispatch_prompt TEXT;

    UPDATE agent_seen SET brief_confirmed = 1 WHERE turn_at IS NOT NULL;

    CREATE UNIQUE INDEX IF NOT EXISTS mission_cohorts_attempt_key_uq
      ON mission_cohorts (cohort_id, attempt_key)
      WHERE attempt_key IS NOT NULL;

    INSERT OR IGNORE INTO mission_cohort_meta (cohort_id, parent_session, expected_count, failed_count, settled_notified, created_at)
    SELECT cohort_id, parent_session, COUNT(*), 0, 1, MIN(created_at)
    FROM mission_cohorts
    GROUP BY cohort_id
    HAVING COUNT(*) > 0
      AND SUM(CASE WHEN settled = 0 THEN 1 ELSE 0 END) = 0;

    UPDATE mission_cohort_meta
    SET settled_notified = 1
    WHERE (SELECT COUNT(*) FROM mission_cohorts c WHERE c.cohort_id = mission_cohort_meta.cohort_id) >= MAX(1, expected_count - failed_count)
      AND (SELECT COUNT(*) FROM mission_cohorts c WHERE c.cohort_id = mission_cohort_meta.cohort_id) > 0
      AND NOT EXISTS (SELECT 1 FROM mission_cohorts c WHERE c.cohort_id = mission_cohort_meta.cohort_id AND c.settled = 0);

    UPDATE agent_mail
    SET dedupe_key = 'cohort:' || (
      SELECT c.cohort_id FROM mission_cohorts c
      WHERE c.parent_session = agent_mail.to_session
        AND instr(agent_mail.body, 'Cohort ' || c.cohort_id || ' settled (') > 0
      ORDER BY length(c.cohort_id) DESC, c.created_at DESC
      LIMIT 1
    )
    WHERE kind = 'notice' AND dedupe_key IS NULL
      AND EXISTS (
        SELECT 1 FROM mission_cohorts c
        WHERE c.parent_session = agent_mail.to_session
          AND instr(agent_mail.body, 'Cohort ' || c.cohort_id || ' settled (') > 0
      );

    CREATE TABLE IF NOT EXISTS mission_cohort_failures (
      cohort_id TEXT NOT NULL,
      attempt_key TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (cohort_id, attempt_key)
    );

    CREATE TABLE IF NOT EXISTS mission_cohort_pending_ops (
      op_key TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      cohort_id TEXT,
      parent_session TEXT NOT NULL,
      child_session TEXT,
      attempt_key TEXT,
      summary TEXT,
      created_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS agent_stop_requests (
      session_id TEXT PRIMARY KEY,
      parent_session TEXT NOT NULL,
      summary TEXT NOT NULL,
      state TEXT NOT NULL DEFAULT 'preparing',
      runner_pid INTEGER,
      call_key TEXT,
      created_at INTEGER NOT NULL
    );

    CREATE TABLE IF NOT EXISTS agent_stopped_sessions (
      session_id TEXT PRIMARY KEY,
      stopped_at INTEGER NOT NULL
    );
  `,
  // Visual artifact appearance mode ('system' | 'custom') persisted across artifacts & revision snapshots.
  `
    ALTER TABLE artifacts ADD COLUMN appearance TEXT;
    ALTER TABLE artifact_revisions ADD COLUMN appearance TEXT;
  `,
  // Durable append-only orchestration choreography events for Constellation live view & replay scrubber.
  `
    CREATE TABLE IF NOT EXISTS orchestration_events (
      id TEXT PRIMARY KEY,
      root_session TEXT NOT NULL,
      at INTEGER NOT NULL,
      kind TEXT NOT NULL,
      from_session TEXT,
      to_session TEXT,
      cohort_id TEXT,
      label TEXT NOT NULL,
      summary TEXT NOT NULL,
      state_hint TEXT
    );
    CREATE INDEX IF NOT EXISTS orchestration_events_root_at ON orchestration_events (root_session, at);
  `,
  // Adaptive Flow snooze entries (human-authenticated, optimistic revision-bound auto-resurfacing).
  `
    CREATE TABLE IF NOT EXISTS flow_snoozes (
      item_id TEXT PRIMARY KEY,
      revision TEXT NOT NULL,
      snoozed_until INTEGER NOT NULL,
      created_at INTEGER NOT NULL
    );
  `,
];

/** Bump to rebuild the index (its tables are dropped and made again). */
const INDEX_VERSION = 3;
const INDEX_TABLES = `
  CREATE TABLE transcript_meta (
    path TEXT PRIMARY KEY,
    size INTEGER NOT NULL,
    mtime REAL NOT NULL,
    cwd TEXT,
    first_prompt TEXT,
    tail_title TEXT,
    checklist TEXT,
    outcome TEXT
  );
`;

/** Where a host that stopped on purpose says why (read by `tools/service.ts status`). */
export const stoppedFile = (stateDir: string) => join(stateDir, 'stopped.json');

export function recordStopped(stateDir: string, reason: string): void {
  writeFileSync(stoppedFile(stateDir), JSON.stringify({ at: new Date().toISOString(), reason }, null, 2));
}

export function clearStopped(stateDir: string): void {
  rmSync(stoppedFile(stateDir), { force: true });
}

/** A step of Superspace's own data failed: the host stops rather than lose that data. */
export class MigrationError extends Error {}

export class Db {
  readonly sql: DatabaseSync;

  constructor(file: string) {
    this.sql = new DatabaseSync(file, { timeout: 2000 });
    this.sql.exec('PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;');
    this.migrateData();
    this.ensureGoalColumns();
    this.ensureIndex();
  }

  /**
   * The state folder's database. A file that isn't a usable database (damaged, or not SQLite)
   * is moved aside, never deleted, and a new one started, so the host doesn't stop over it:
   * conversations live in the agents' files, and the move keeps Superspace's own data for a
   * look. A failed data migration still stops the host: it must never quietly lose that data.
   */
  static in(stateDir: string, log: (msg: string) => void = console.error): Db {
    const file = join(stateDir, 'superspace.db');
    try {
      return new Db(file);
    } catch (err) {
      if (err instanceof MigrationError) throw err;
      const aside = `${file}.corrupt-${Date.now()}`;
      for (const suffix of ['', '-wal', '-shm']) if (existsSync(file + suffix)) renameSync(file + suffix, aside + suffix);
      log(`Superspace's database could not be opened (${(err as Error).message}); moved it to ${aside} and started a new one.`);
      return new Db(file);
    }
  }

  private migrateData(): void {
    const at = Number((this.sql.prepare('PRAGMA user_version').get() as { user_version: number }).user_version);
    for (let v = at; v < DATA_MIGRATIONS.length; v++) {
      // One transaction per step: a failure leaves the data as it was, and the host stops.
      this.sql.exec('BEGIN');
      try {
        this.sql.exec(DATA_MIGRATIONS[v]);
        this.sql.exec(`PRAGMA user_version = ${v + 1}`);
        this.sql.exec('COMMIT');
      } catch (err) {
        try {
          this.sql.exec('ROLLBACK');
        } catch {
          // The step's own error is the one to report.
        }
        throw new MigrationError(`Superspace's database could not be updated (step ${v + 1}): ${(err as Error).message}`);
      }
    }
  }

  /** Idempotently ensures additive Goal verification columns and push-dedupe table exist without breaking existing DBs. */
  private ensureGoalColumns(): void {
    const cols = this.sql.prepare('PRAGMA table_info(goals)').all() as Array<{ name: string }>;
    const existing = new Set(cols.map((c) => c.name));
    if (existing.size > 0) {
      if (!existing.has('check_command')) {
        this.sql.exec('ALTER TABLE goals ADD COLUMN check_command TEXT');
      }
      if (!existing.has('last_check_json')) {
        this.sql.exec('ALTER TABLE goals ADD COLUMN last_check_json TEXT');
      }
      if (!existing.has('resolved_verify_backend')) {
        this.sql.exec('ALTER TABLE goals ADD COLUMN resolved_verify_backend TEXT');
      }
      if (!existing.has('check_in_flight_at')) {
        this.sql.exec('ALTER TABLE goals ADD COLUMN check_in_flight_at INTEGER');
      }
    }
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS goal_push_sent (
        goal_id TEXT NOT NULL,
        revision INTEGER NOT NULL,
        sent_at INTEGER NOT NULL,
        PRIMARY KEY (goal_id, revision)
      );
    `);
  }

  private ensureIndex(): void {
    this.sql.exec('CREATE TABLE IF NOT EXISTS index_info (key TEXT PRIMARY KEY, value TEXT)');
    const row = this.sql.prepare("SELECT value FROM index_info WHERE key = 'version'").get() as { value: string } | undefined;
    if (Number(row?.value) === INDEX_VERSION) {
      try {
        this.sql.prepare('SELECT 1 FROM transcript_meta LIMIT 1').get();
        return;
      } catch {
        // Damaged: rebuilt below.
      }
    }
    // Missing, older or broken: it only caches what the agents' files say, so start it afresh.
    this.sql.exec('DROP TABLE IF EXISTS transcript_meta');
    this.sql.exec(INDEX_TABLES);
    this.sql.prepare("INSERT OR REPLACE INTO index_info (key, value) VALUES ('version', ?)").run(String(INDEX_VERSION));
  }

  close(): void {
    this.sql.close();
  }
}
