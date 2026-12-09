// Sessions Oskar has archived: hidden from Superspace's list, nothing else. It is
// Superspace's own view state (in its database); no session, transcript or worktree is
// touched, and archiving doesn't stop a running session.

import { existsSync, readFileSync, renameSync } from 'node:fs';
import { join } from 'node:path';
import type { Db } from './db.ts';

export class Archive {
  private db: Db;
  private ids = new Set<string>();

  constructor(db: Db, stateDir?: string) {
    this.db = db;
    if (stateDir) this.importOld(join(stateDir, 'archived.json'));
    for (const row of db.sql.prepare('SELECT session_id FROM archived').all() as { session_id: string }[]) this.ids.add(row.session_id);
  }

  /** Once: the archive as earlier versions kept it, in archived.json (all of it, or none). */
  private importOld(file: string): void {
    const done = this.db.sql.prepare("SELECT value FROM index_info WHERE key = 'archive-imported'").get();
    if (done || !existsSync(file)) return;
    try {
      const saved = JSON.parse(readFileSync(file, 'utf8'));
      const add = this.db.sql.prepare('INSERT OR IGNORE INTO archived (session_id, at, by) VALUES (?, ?, ?)');
      this.db.sql.exec('BEGIN');
      try {
        if (saved && typeof saved === 'object' && !Array.isArray(saved))
          for (const [id, v] of Object.entries<any>(saved)) add.run(id, Number(v?.at) || Date.now(), String(v?.by ?? 'unknown'));
        // Marked here, so a session unarchived later is never archived again by a second import.
        this.db.sql.prepare("INSERT OR REPLACE INTO index_info (key, value) VALUES ('archive-imported', '1')").run();
        this.db.sql.exec('COMMIT');
      } catch (err) {
        this.db.sql.exec('ROLLBACK');
        throw err;
      }
    } catch {
      return; // Unreadable: leave it for a look by hand.
    }
    try {
      renameSync(file, `${file}.imported`);
    } catch {
      // Only tidiness: the import is recorded in the database.
    }
  }

  has(id: string): boolean {
    return this.ids.has(id);
  }

  async set(id: string, archived: boolean, by: string): Promise<void> {
    if (archived) {
      this.db.sql.prepare('INSERT OR REPLACE INTO archived (session_id, at, by) VALUES (?, ?, ?)').run(id, Date.now(), by);
      this.ids.add(id);
    } else {
      this.db.sql.prepare('DELETE FROM archived WHERE session_id = ?').run(id);
      this.ids.delete(id);
    }
  }
}
