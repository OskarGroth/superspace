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
import { closeSync, constants, existsSync, fstatSync, openSync, readdirSync, readSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';

type DataMigration = string | ((sql: DatabaseSync) => void);

/** Steps for Superspace's own data, in order; PRAGMA user_version counts those applied. */
const DATA_MIGRATIONS: DataMigration[] = [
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
  // 22: Fold ad-hoc goal verification columns + push-dedupe table into numbered migrations and add goals.work_id.
  (sql: DatabaseSync) => {
    const cols = sql.prepare('PRAGMA table_info(goals)').all() as Array<{ name: string }>;
    const existing = new Set(cols.map((c) => c.name));
    if (existing.size > 0) {
      if (!existing.has('check_command')) sql.exec('ALTER TABLE goals ADD COLUMN check_command TEXT');
      if (!existing.has('last_check_json')) sql.exec('ALTER TABLE goals ADD COLUMN last_check_json TEXT');
      if (!existing.has('resolved_verify_backend')) sql.exec('ALTER TABLE goals ADD COLUMN resolved_verify_backend TEXT');
      if (!existing.has('check_in_flight_at')) sql.exec('ALTER TABLE goals ADD COLUMN check_in_flight_at INTEGER');
      if (!existing.has('work_id')) sql.exec('ALTER TABLE goals ADD COLUMN work_id TEXT');
      sql.exec('CREATE INDEX IF NOT EXISTS goals_work_id ON goals (work_id)');
    }
    sql.exec(`
      CREATE TABLE IF NOT EXISTS goal_push_sent (
        goal_id TEXT NOT NULL,
        revision INTEGER NOT NULL,
        sent_at INTEGER NOT NULL,
        PRIMARY KEY (goal_id, revision)
      );
    `);
  },
  // 23: Canonical Work Ledger (`work_items`, `work_links`, `work_operations`) migrated in place from `mission_tasks`.
  (sql: DatabaseSync) => {
    sql.exec(`
      CREATE TABLE work_items (
        id TEXT PRIMARY KEY,
        space_id TEXT NOT NULL DEFAULT 'main',
        project_key TEXT,
        parent_id TEXT REFERENCES work_items(id) ON DELETE SET NULL,
        title TEXT NOT NULL,
        description TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        creator_session TEXT,
        delegate_thread TEXT,
        cohort_id TEXT,
        depends_on_json TEXT NOT NULL DEFAULT '[]',
        outcome_note TEXT,
        blocked_note TEXT,
        revision INTEGER NOT NULL DEFAULT 1,
        shipped_at INTEGER,
        shipped_by TEXT,
        archived_at INTEGER,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE INDEX work_items_status_archived_updated ON work_items (status, archived_at, updated_at);
      CREATE INDEX work_items_project_status ON work_items (project_key, status);
      CREATE INDEX work_items_parent ON work_items (parent_id);
      CREATE INDEX work_items_delegate_thread ON work_items (delegate_thread);

      CREATE TABLE work_links (
        work_id TEXT NOT NULL REFERENCES work_items(id) ON DELETE CASCADE,
        kind TEXT NOT NULL,
        target TEXT NOT NULL,
        role TEXT NOT NULL DEFAULT 'linked',
        version TEXT,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (work_id, kind, target, role)
      );
      CREATE INDEX work_links_kind_target ON work_links (kind, target);

      CREATE TABLE work_operations (
        actor TEXT NOT NULL,
        operation_id TEXT NOT NULL,
        request_hash TEXT NOT NULL,
        work_id TEXT NOT NULL,
        result_json TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (actor, operation_id)
      );
    `);

    const hasMissionTasks = sql
      .prepare("SELECT 1 AS ok FROM sqlite_master WHERE type = 'table' AND name = 'mission_tasks'")
      .get() as { ok?: number } | undefined;

    if (hasMissionTasks?.ok === 1) {
      sql.exec(`
        INSERT INTO work_items (
          id, space_id, project_key, parent_id, title, description, status,
          creator_session, delegate_thread, cohort_id, depends_on_json,
          outcome_note, blocked_note, revision, shipped_at, shipped_by, archived_at,
          created_at, updated_at
        )
        SELECT
          m.id,
          COALESCE(NULLIF(trim(m.space_id), ''), 'main'),
          NULL,
          NULL,
          m.title,
          m.description,
          CASE m.status
            WHEN 'in_progress' THEN 'active'
            WHEN 'failed' THEN 'blocked'
            WHEN 'pending' THEN 'pending'
            WHEN 'active' THEN 'active'
            WHEN 'blocked' THEN 'blocked'
            WHEN 'review' THEN 'review'
            WHEN 'done' THEN 'done'
            WHEN 'canceled' THEN 'canceled'
            ELSE 'pending'
          END,
          m.creator_session,
          CASE
            WHEN m.owner_session IS NOT NULL AND trim(m.owner_session) != ''
            THEN COALESCE(
              (SELECT ts.thread_id FROM thread_segments ts WHERE ts.session_id = trim(m.owner_session) LIMIT 1),
              trim(m.owner_session)
            )
            ELSE NULL
          END,
          m.cohort_id,
          COALESCE(m.depends_on_json, '[]'),
          m.outcome_note,
          CASE
            WHEN m.status = 'failed' THEN COALESCE(NULLIF(trim(m.outcome_note), ''), 'Migrated from failed task')
            WHEN m.status = 'blocked' THEN NULLIF(trim(m.outcome_note), '')
            ELSE NULL
          END,
          1,
          CASE WHEN m.status = 'done' THEN m.updated_at ELSE NULL END,
          NULL,
          NULL,
          m.created_at,
          m.updated_at
        FROM mission_tasks m;

        INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
        SELECT
          m.id,
          'artifact',
          trim(m.outcome_artifact_id),
          'outcome',
          NULL,
          COALESCE(NULLIF(trim(m.creator_session), ''), 'migration'),
          m.updated_at
        FROM mission_tasks m
        WHERE m.outcome_artifact_id IS NOT NULL AND trim(m.outcome_artifact_id) != '';

        INSERT OR IGNORE INTO work_links (work_id, kind, target, role, version, created_by, created_at)
        SELECT
          m.id,
          'thread',
          COALESCE(
            (SELECT ts.thread_id FROM thread_segments ts WHERE ts.session_id = trim(m.owner_session) LIMIT 1),
            trim(m.owner_session)
          ),
          'builder',
          NULL,
          COALESCE(NULLIF(trim(m.creator_session), ''), 'migration'),
          m.created_at
        FROM mission_tasks m
        WHERE m.owner_session IS NOT NULL AND trim(m.owner_session) != '';

        DROP TABLE mission_tasks;
      `);
    }
  },
  // 24: Idempotently upgrade any early v23 `work_links` table from 3-column PK to 4-column PK `(work_id, kind, target, role)`.
  (sql: DatabaseSync) => {
    const cols = sql.prepare('PRAGMA table_info(work_links)').all() as Array<{ name: string; pk: number }>;
    const roleCol = cols.find((c) => c.name === 'role');
    if (!roleCol || Number(roleCol.pk) > 0) return;
    sql.exec(`
      CREATE TABLE work_links_v24 (
        work_id TEXT NOT NULL REFERENCES work_items(id) ON DELETE CASCADE,
        kind TEXT NOT NULL,
        target TEXT NOT NULL,
        role TEXT NOT NULL DEFAULT 'linked',
        version TEXT,
        created_by TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (work_id, kind, target, role)
      );
      INSERT INTO work_links_v24 (work_id, kind, target, role, version, created_by, created_at)
      SELECT work_id, kind, target, role, version, created_by, created_at FROM work_links;
      DROP TABLE work_links;
      ALTER TABLE work_links_v24 RENAME TO work_links;
      CREATE INDEX work_links_kind_target ON work_links (kind, target);
    `);
  },
  // 25: Durable pre-launch reservation columns (`launch_attempt_id`, `reserved_at`) on `work_items`.
  (sql: DatabaseSync) => {
    const cols = sql.prepare('PRAGMA table_info(work_items)').all() as Array<{ name: string }>;
    const existing = new Set(cols.map((c) => c.name));
    if (existing.size === 0) return;
    if (!existing.has('launch_attempt_id')) sql.exec('ALTER TABLE work_items ADD COLUMN launch_attempt_id TEXT');
    if (!existing.has('reserved_at')) sql.exec('ALTER TABLE work_items ADD COLUMN reserved_at INTEGER');
    sql.exec(
      'CREATE INDEX IF NOT EXISTS work_items_launch_attempt ON work_items (launch_attempt_id) WHERE launch_attempt_id IS NOT NULL',
    );
  },
  // 26: Atomic async idempotency state (`status`) on `work_operations` & monotonic `version` on `flow_snoozes`.
  (sql: DatabaseSync) => {
    const opCols = sql.prepare('PRAGMA table_info(work_operations)').all() as Array<{ name: string }>;
    const existingOp = new Set(opCols.map((c) => c.name));
    if (existingOp.size > 0 && !existingOp.has('status')) {
      sql.exec("ALTER TABLE work_operations ADD COLUMN status TEXT NOT NULL DEFAULT 'completed'");
    }
    const snoozeCols = sql.prepare('PRAGMA table_info(flow_snoozes)').all() as Array<{ name: string }>;
    const existingSnooze = new Set(snoozeCols.map((c) => c.name));
    if (existingSnooze.size > 0 && !existingSnooze.has('version')) {
      sql.exec('ALTER TABLE flow_snoozes ADD COLUMN version INTEGER NOT NULL DEFAULT 1');
    }
  },
  // 27: Lightweight first-class Milestones (`kind` column on `work_items`: 'task' | 'milestone').
  (sql: DatabaseSync) => {
    const cols = sql.prepare('PRAGMA table_info(work_items)').all() as Array<{ name: string }>;
    const existing = new Set(cols.map((c) => c.name));
    if (existing.size === 0) return;
    if (!existing.has('kind')) {
      sql.exec("ALTER TABLE work_items ADD COLUMN kind TEXT NOT NULL DEFAULT 'task'");
    }
  },
  // 28: Revision-bound immutable review snapshots on `review_requests` and `goal_audits`.
  (sql: DatabaseSync) => {
    const revCols = sql.prepare('PRAGMA table_info(review_requests)').all() as Array<{ name: string }>;
    const existingRev = new Set(revCols.map((c) => c.name));
    if (existingRev.size > 0) {
      if (!existingRev.has('auditor_session_id')) sql.exec('ALTER TABLE review_requests ADD COLUMN auditor_session_id TEXT');
      if (!existingRev.has('evidence_head_oid')) sql.exec('ALTER TABLE review_requests ADD COLUMN evidence_head_oid TEXT');
      if (!existingRev.has('evidence_diff_digest')) sql.exec('ALTER TABLE review_requests ADD COLUMN evidence_diff_digest TEXT');
      if (!existingRev.has('evidence_packet_digest')) sql.exec('ALTER TABLE review_requests ADD COLUMN evidence_packet_digest TEXT');
      if (!existingRev.has('evidence_truncated')) sql.exec('ALTER TABLE review_requests ADD COLUMN evidence_truncated INTEGER');
      if (!existingRev.has('post_review_head_oid')) sql.exec('ALTER TABLE review_requests ADD COLUMN post_review_head_oid TEXT');
      if (!existingRev.has('post_review_diff_digest')) sql.exec('ALTER TABLE review_requests ADD COLUMN post_review_diff_digest TEXT');
      sql.exec(
        'CREATE INDEX IF NOT EXISTS review_requests_auditor ON review_requests (auditor_session_id) WHERE auditor_session_id IS NOT NULL',
      );
    }
    const auditCols = sql.prepare('PRAGMA table_info(goal_audits)').all() as Array<{ name: string }>;
    const existingAudit = new Set(auditCols.map((c) => c.name));
    if (existingAudit.size > 0) {
      if (!existingAudit.has('evidence_head_oid')) sql.exec('ALTER TABLE goal_audits ADD COLUMN evidence_head_oid TEXT');
      if (!existingAudit.has('evidence_diff_digest')) sql.exec('ALTER TABLE goal_audits ADD COLUMN evidence_diff_digest TEXT');
    }
  },
  // 29: Idempotently add post-review drift columns for DBs already migrated to v28.
  (sql: DatabaseSync) => {
    const revCols = sql.prepare('PRAGMA table_info(review_requests)').all() as Array<{ name: string }>;
    const existingRev = new Set(revCols.map((c) => c.name));
    if (existingRev.size > 0) {
      if (!existingRev.has('post_review_head_oid')) sql.exec('ALTER TABLE review_requests ADD COLUMN post_review_head_oid TEXT');
      if (!existingRev.has('post_review_diff_digest')) sql.exec('ALTER TABLE review_requests ADD COLUMN post_review_diff_digest TEXT');
    }
  },
  // 30: Structured P0–P3 review findings with live lineHash anchors, votes, and Fix Selected state.
  `
    CREATE TABLE IF NOT EXISTS review_findings (
      id TEXT PRIMARY KEY,
      review_id TEXT NOT NULL,
      source_session_id TEXT NOT NULL,
      title TEXT NOT NULL,
      body TEXT NOT NULL,
      priority INTEGER NOT NULL,
      category TEXT,
      tags_json TEXT NOT NULL DEFAULT '[]',
      confidence REAL NOT NULL DEFAULT 0.5,
      anchor_json TEXT,
      outdated INTEGER NOT NULL DEFAULT 0,
      excerpt TEXT,
      suggestion TEXT,
      raised_by_json TEXT NOT NULL DEFAULT '[]',
      votes_json TEXT NOT NULL DEFAULT '[]',
      state TEXT NOT NULL DEFAULT 'open',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS review_findings_review_id ON review_findings (review_id);
    CREATE INDEX IF NOT EXISTS review_findings_source_session_id ON review_findings (source_session_id);
  `,
  // 31: Persisted sandbox proxy allow/deny domain rules + non-blocking Goal quota pace warnings.
  (sql: DatabaseSync) => {
    sql.exec(`
      CREATE TABLE IF NOT EXISTS sandbox_domain_rules (
        scope TEXT NOT NULL,
        scope_key TEXT NOT NULL DEFAULT '',
        action TEXT NOT NULL,
        pattern TEXT NOT NULL,
        created_by TEXT NOT NULL DEFAULT 'human',
        created_at INTEGER NOT NULL,
        PRIMARY KEY (scope, scope_key, action, pattern)
      );
      CREATE INDEX IF NOT EXISTS sandbox_domain_rules_scope ON sandbox_domain_rules (scope, scope_key);
    `);
    const goalCols = sql.prepare('PRAGMA table_info(goals)').all() as Array<{ name: string }>;
    const existingGoals = new Set(goalCols.map((c) => c.name));
    if (existingGoals.size > 0 && !existingGoals.has('quota_pace_warning')) {
      sql.exec('ALTER TABLE goals ADD COLUMN quota_pace_warning TEXT');
    }
  },
  // 32: Host-owned scheduled Routines (`routines`, `routine_runs`) with quiet-by-default surfacing.
  `
    CREATE TABLE IF NOT EXISTS routines (
      id TEXT PRIMARY KEY,
      space_id TEXT NOT NULL DEFAULT 'main',
      title TEXT NOT NULL,
      prompt TEXT NOT NULL,
      cwd TEXT NOT NULL,
      project_key TEXT,
      backend TEXT NOT NULL DEFAULT 'claude',
      profile TEXT,
      model TEXT,
      session_mode TEXT NOT NULL DEFAULT 'fresh_worktree',
      schedule_text TEXT NOT NULL,
      schedule_spec_json TEXT NOT NULL,
      timezone TEXT NOT NULL,
      enabled INTEGER NOT NULL DEFAULT 0,
      drafted_by TEXT,
      skip_when_quota_tight INTEGER NOT NULL DEFAULT 1,
      check_command TEXT,
      max_turns INTEGER NOT NULL DEFAULT 6,
      max_wall_ms INTEGER NOT NULL DEFAULT 1800000,
      rolling_session_id TEXT,
      next_run_at INTEGER,
      last_run_at INTEGER,
      last_run_id TEXT,
      last_run_status TEXT,
      last_summary TEXT,
      revision INTEGER NOT NULL DEFAULT 1,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      archived_at INTEGER
    );
    CREATE INDEX IF NOT EXISTS idx_routines_next_run ON routines (enabled, archived_at, next_run_at);

    CREATE TABLE IF NOT EXISTS routine_runs (
      id TEXT PRIMARY KEY,
      routine_id TEXT NOT NULL REFERENCES routines(id) ON DELETE CASCADE,
      trigger TEXT NOT NULL,
      status TEXT NOT NULL,
      started_at INTEGER NOT NULL,
      finished_at INTEGER,
      session_id TEXT,
      goal_id TEXT,
      work_id TEXT,
      worktree_path TEXT,
      summary TEXT,
      reason TEXT,
      has_changes INTEGER,
      surfaced_to_now INTEGER
    );
    CREATE INDEX IF NOT EXISTS idx_routine_runs_routine_started ON routine_runs (routine_id, started_at DESC);
    CREATE INDEX IF NOT EXISTS idx_routine_runs_goal ON routine_runs (goal_id) WHERE goal_id IS NOT NULL;
  `,
  // 33: Host-owned Inline Cross-Model @Mentions (`inline_mentions`, `inline_mention_requests`) with sticky per-thread sidekick reuse.
  `
    CREATE TABLE IF NOT EXISTS inline_mention_requests (
      parent_session_id TEXT NOT NULL,
      client_id TEXT NOT NULL,
      sig TEXT NOT NULL,
      targets_json TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (parent_session_id, client_id)
    );

    CREATE TABLE IF NOT EXISTS inline_mentions (
      id TEXT PRIMARY KEY,
      parent_session_id TEXT NOT NULL,
      child_session_id TEXT NOT NULL,
      handle TEXT NOT NULL,
      backend TEXT NOT NULL,
      profile TEXT,
      model TEXT,
      prompt TEXT NOT NULL,
      raw_input TEXT NOT NULL,
      reply_to_excerpt TEXT,
      status TEXT NOT NULL DEFAULT 'running',
      reply_text TEXT,
      error TEXT,
      client_id TEXT,
      reused_session INTEGER NOT NULL DEFAULT 0,
      delivery_client_id TEXT,
      turn_started_at INTEGER,
      context_watermark_ms INTEGER,
      context_entry_id TEXT,
      context_entry_count INTEGER,
      context_consumed INTEGER NOT NULL DEFAULT 0,
      baseline_turn_at INTEGER,
      baseline_reply_digest TEXT,
      baseline_error TEXT,
      child_cwd TEXT,
      forward_client_id TEXT,
      forward_delivery_id TEXT,
      forward_attempt INTEGER NOT NULL DEFAULT 0,
      forwarded_at INTEGER,
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      finished_at INTEGER,
      dismissed_at INTEGER
    );
    CREATE INDEX IF NOT EXISTS idx_inline_mentions_parent_created
      ON inline_mentions (parent_session_id, created_at);
    CREATE INDEX IF NOT EXISTS idx_inline_mentions_child
      ON inline_mentions (child_session_id);
    CREATE UNIQUE INDEX IF NOT EXISTS idx_inline_mentions_idempotency
      ON inline_mentions (parent_session_id, client_id, handle)
      WHERE client_id IS NOT NULL;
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

export interface CorruptionRecoveryInfo {
  at: number;
  backupPath: string;
  reason: string;
}

const SQLITE_CORRUPT = 11;
const SQLITE_NOTADB = 26;
const MAX_PRE_MIGRATION_BACKUPS = 2;
const SQLITE_HEADER_MAGIC = Buffer.from('SQLite format 3\0', 'ascii');

function escapeRegex(raw: string): string {
  return raw.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function isValidSqliteBackupFile(path: string): boolean {
  let fd: number | undefined;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const st = fstatSync(fd);
    if (!st.isFile() || st.size < SQLITE_HEADER_MAGIC.length) return false;
    const header = Buffer.alloc(SQLITE_HEADER_MAGIC.length);
    const bytesRead = readSync(fd, header, 0, header.length, 0);
    return bytesRead === header.length && header.equals(SQLITE_HEADER_MAGIC);
  } catch {
    return false;
  } finally {
    if (fd !== undefined) {
      try {
        closeSync(fd);
      } catch {
        // Ignore close failure.
      }
    }
  }
}

/**
 * True ONLY for genuine SQLite database corruption errors (`SQLITE_CORRUPT`, `SQLITE_NOTADB`,
 * malformed disk image, or non-database file).
 * - If an error carries a numeric SQLite `errcode`, ONLY `SQLITE_CORRUPT` (11) or `SQLITE_NOTADB` (26)
 *   (comparing primary code `errcode & 0xff`) returns true — never falling through to message regexes.
 * - If an error carries an OS `errno` or non-SQLite error `code` (e.g. `EACCES`, `EIO`, `ENOSPC`),
 *   it returns false immediately so filesystem paths can never masquerade as corruption text.
 * - If `err` is a `MigrationError` wrapping an underlying corruption `cause`, inspects `err.cause`.
 */
export function isSqliteCorruptionError(err: unknown): boolean {
  if (!err || typeof err !== 'object') return false;
  if (err instanceof MigrationError) {
    return err.cause !== undefined && isSqliteCorruptionError(err.cause);
  }
  const e = err as { errcode?: unknown; errno?: unknown; code?: unknown; errstr?: unknown; message?: unknown };
  if (typeof e.errcode === 'number') {
    const primary = e.errcode & 0xff;
    return primary === SQLITE_CORRUPT || primary === SQLITE_NOTADB;
  }
  if (typeof e.errno === 'number') return false;
  if (typeof e.code === 'string' && e.code !== 'ERR_SQLITE_ERROR' && /^[A-Z][A-Z0-9_]+$/.test(e.code)) {
    return false;
  }
  const text = `${typeof e.errstr === 'string' ? e.errstr : ''} ${typeof e.message === 'string' ? e.message : ''}`;
  return /\bSQLITE_CORRUPT\b|\bSQLITE_NOTADB\b|database disk image is malformed|file is not a database/i.test(text);
}

export class Db {
  readonly sql: DatabaseSync;
  readonly file: string;
  /** Non-null when `Db.in()` quarantined a genuinely corrupt database file and started a fresh one. */
  recoveredFromCorruption: CorruptionRecoveryInfo | null = null;

  constructor(file: string, opts?: { timeout?: number; onCorruptionBeforeClose?: (err: unknown) => void }) {
    this.file = file;
    this.sql = new DatabaseSync(file, { timeout: opts?.timeout ?? 2000 });
    try {
      this.sql.exec('PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;');
      this.migrateData();
      this.sql.exec('PRAGMA foreign_keys = ON;');
      this.ensureIndex();
    } catch (err) {
      let quarantineErr: unknown;
      // Quarantine corrupt file + -wal/-shm BEFORE closing, because SQLite unlinks -wal/-shm on close().
      if (isSqliteCorruptionError(err) && opts?.onCorruptionBeforeClose) {
        try {
          opts.onCorruptionBeforeClose(err);
        } catch (qErr) {
          quarantineErr = qErr;
        }
      }
      try {
        this.sql.close();
      } catch {
        // Keep the original error.
      }
      if (quarantineErr !== undefined) throw quarantineErr;
      throw err;
    }
  }

  /**
   * The state folder's database. A file that fails with genuine SQLite corruption (`SQLITE_CORRUPT`
   * / `SQLITE_NOTADB`) is moved aside (never deleted), a fresh DB is started, and
   * `recoveredFromCorruption` is recorded so `/api/health` surfaces it visibly.
   * Transient errors (`SQLITE_BUSY`, `SQLITE_LOCKED`, permission/I/O errors) and non-corruption
   * migration failures throw visibly rather than silently wiping user data.
   */
  static in(stateDir: string, log: (msg: string) => void = console.error, opts?: { timeout?: number }): Db {
    const file = join(stateDir, 'superspace.db');
    let quarantined: { now: number; aside: string; movedMain: boolean } | undefined;
    const quarantineFiles = () => {
      if (quarantined) return quarantined;
      const now = Date.now();
      const aside = `${file}.corrupt-${now}`;
      const moved: Array<{ src: string; dst: string }> = [];
      let movedMain = false;
      try {
        for (const suffix of ['', '-wal', '-shm']) {
          const src = file + suffix;
          if (!existsSync(src)) continue;
          const dst = aside + suffix;
          try {
            renameSync(src, dst);
            moved.push({ src, dst });
            if (suffix === '') movedMain = true;
          } catch (err) {
            if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') continue;
            throw err;
          }
        }
      } catch (err) {
        // Roll back already-moved files in reverse order so main DB is never separated from its WAL/SHM.
        for (let i = moved.length - 1; i >= 0; i--) {
          const { src, dst } = moved[i]!;
          try {
            renameSync(dst, src);
          } catch {
            // Best-effort rollback; rethrow original quarantine error.
          }
        }
        throw err;
      }
      quarantined = { now, aside, movedMain };
      return quarantined;
    };
    try {
      return new Db(file, { ...opts, onCorruptionBeforeClose: quarantineFiles });
    } catch (err) {
      if (!isSqliteCorruptionError(err)) throw err;
      const { now, aside, movedMain } = quarantineFiles();
      if (!movedMain || !existsSync(aside)) {
        throw new Error(
          `Superspace's database is corrupted (${(err as Error).message}), but the corrupt file could not be safely quarantined at ${aside}.`,
          { cause: err },
        );
      }
      const rootErr = err instanceof MigrationError && err.cause instanceof Error ? err.cause : (err as Error);
      const reason = rootErr.message || 'SQLite database corruption';
      log(`Superspace's database could not be opened (${reason}); moved it to ${aside} and started a new one.`);
      const fresh = new Db(file, opts);
      fresh.recoveredFromCorruption = { at: now, backupPath: aside, reason };
      return fresh;
    }
  }

  /**
   * Writes a consistent standalone SQLite backup snapshot (safe in WAL mode) via `VACUUM INTO`
   * and atomically renames it into `destPath`.
   */
  createBackup(destPath: string): string {
    const tmpPath = `${destPath}.tmp-${process.pid}-${Date.now()}-${Math.random().toString(16).slice(2, 8)}`;
    try {
      this.sql.prepare('VACUUM INTO ?').run(tmpPath);
      renameSync(tmpPath, destPath);
      return destPath;
    } catch (err) {
      try {
        rmSync(tmpPath, { force: true });
      } catch {
        // Ignore cleanup failure.
      }
      throw err;
    }
  }

  private backupBeforeMigration(fromVersion: number): void {
    if (!this.file || this.file === ':memory:') return;
    let size = 0;
    try {
      size = statSync(this.file).size;
    } catch (err) {
      if ((err as NodeJS.ErrnoException)?.code === 'ENOENT') return;
      throw new MigrationError(
        `Superspace could not inspect its database before migration: ${(err as Error).message}`,
        { cause: err },
      );
    }
    if (size <= 0) return;

    const dest = `${this.file}.pre-v${fromVersion}.bak`;
    // Reuse an existing pre-migration snapshot ONLY when it is a non-empty valid SQLite file;
    // otherwise create a fresh backup so empty/corrupt stub files never bypass backup protection.
    if (!isValidSqliteBackupFile(dest)) {
      try {
        this.createBackup(dest);
      } catch (err) {
        throw new MigrationError(
          `Superspace could not create a pre-migration backup (${dest}): ${(err as Error).message}`,
          { cause: err },
        );
      }
    }

    // Keep at most MAX_PRE_MIGRATION_BACKUPS pre-migration backups matching exact basename,
    // ALWAYS preserving the current migration's `dest` backup!
    try {
      const dir = dirname(this.file);
      const exactPattern = new RegExp(`^${escapeRegex(basename(this.file))}\\.pre-v(\\d+)\\.bak$`);
      const others = readdirSync(dir)
        .flatMap((name) => {
          const match = exactPattern.exec(name);
          if (!match?.[1]) return [];
          const full = join(dir, name);
          if (full === dest) return [];
          let mtimeMs = 0;
          try {
            mtimeMs = statSync(full).mtimeMs;
          } catch {
            // Ignore stat error.
          }
          return [{ full, version: Number(match[1]), mtimeMs }];
        })
        .sort((a, b) => b.version - a.version || b.mtimeMs - a.mtimeMs);
      for (const stale of others.slice(Math.max(0, MAX_PRE_MIGRATION_BACKUPS - 1))) {
        rmSync(stale.full, { force: true });
      }
    } catch {
      // Non-fatal backup pruning error.
    }
  }

  private migrateData(): void {
    const at = Number((this.sql.prepare('PRAGMA user_version').get() as { user_version: number }).user_version);
    if (at > 0 && at < DATA_MIGRATIONS.length) {
      this.backupBeforeMigration(at);
    }
    for (let v = at; v < DATA_MIGRATIONS.length; v++) {
      // One transaction per step: a failure leaves the data as it was, and the host stops.
      try {
        this.sql.exec('BEGIN IMMEDIATE');
      } catch (err) {
        throw new MigrationError(
          `Superspace's database could not start migration transaction (step ${v + 1}): ${(err as Error).message}`,
          { cause: err },
        );
      }
      try {
        const step = DATA_MIGRATIONS[v]!;
        if (typeof step === 'function') step(this.sql);
        else this.sql.exec(step);
        this.sql.exec(`PRAGMA user_version = ${v + 1}`);
        this.sql.exec('COMMIT');
      } catch (err) {
        try {
          this.sql.exec('ROLLBACK');
        } catch {
          // The step's own error is the one to report.
        }
        throw new MigrationError(
          `Superspace's database could not be updated (step ${v + 1}): ${(err as Error).message}`,
          { cause: err },
        );
      }
    }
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
