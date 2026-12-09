// The Claude app and terminal conversations Oskar may import, one at a time, as Superspace's
// own copy. They're read only while he picks one (never watched, never kept in Superspace's
// database) and never written: importing makes a branched copy (server/driver.ts).

import { readdir, stat } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import type { ImportableConversation } from '../shared/types.ts';
import { SESSION_ID } from './paths.ts';
import { listProfiles, MAIN, type Profile } from './profiles.ts';
import { livenessIn, readRegistryState } from './registry.ts';
import { projectOf, TranscriptIndex } from './sessions.ts';

interface Found {
  id: string;
  path: string;
  slug: string;
  profile: Profile;
  mtime: number;
}

/** How many a picker shows at most. */
export const PICK_LIMIT = 60;

export class Conversations {
  private profiles: () => Profile[];
  /** In memory only: what the transcripts Oskar looked through say. */
  private index = new TranscriptIndex();

  constructor(profiles: () => Profile[] = listProfiles) {
    this.profiles = profiles;
  }

  /** Every transcript in a profile's folder, as Claude Code keeps them (projects/<folder>/<id>.jsonl). */
  private async scan(profile: Profile): Promise<Found[]> {
    const projects = join(profile.dir, 'projects');
    let slugs: string[];
    try {
      slugs = await readdir(projects);
    } catch {
      return [];
    }
    const found: Found[] = [];
    await Promise.all(
      slugs.map(async (slug) => {
        let files: string[];
        try {
          files = await readdir(join(projects, slug));
        } catch {
          return;
        }
        await Promise.all(
          files.map(async (f) => {
            const id = f.endsWith('.jsonl') ? f.slice(0, -'.jsonl'.length) : '';
            if (!SESSION_ID.test(id)) return;
            const path = join(projects, slug, f);
            const st = await stat(path).catch(() => undefined);
            if (st?.isFile() && st.size > 0) found.push({ id, path, slug, profile, mtime: st.mtimeMs });
          }),
        );
      }),
    );
    return found;
  }

  /**
   * Conversations to pick from, most recent first: those whose title or folder matches `query`,
   * leaving out Superspace's own sessions (`own`). `copies` names the copy an earlier import made.
   * Each says whether it may still be running, which keeps it from being imported now.
   */
  async list(query: string, own: (id: string) => boolean, copies: Map<string, string>, limit = PICK_LIMIT): Promise<ImportableConversation[]> {
    const profiles = this.profiles();
    const [found, registries] = await Promise.all([
      Promise.all(profiles.map((p) => this.scan(p))).then((all) => all.flat()),
      Promise.all(profiles.map(async (p) => [p.name, await readRegistryState(join(p.dir, 'sessions'))] as const)).then((r) => new Map(r)),
    ]);
    const candidates = found.filter((f) => !own(f.id)).sort((a, b) => b.mtime - a.mtime);
    const words = query.toLowerCase().split(/\s+/).filter(Boolean);
    const out: ImportableConversation[] = [];
    const now = Date.now();
    // Without a search only the most recent are read; a search reads each title once (then from memory).
    for (let i = 0; i < candidates.length && out.length < limit; i += 16) {
      const batch = candidates.slice(i, i + 16);
      const read = await Promise.all(batch.map(async (f) => ({ f, info: await this.index.read(f.path) })));
      for (const { f, info } of read) {
        if (!info || out.length >= limit) continue;
        const cwd = info.cwd ?? '';
        const project = projectOf(info.cwd, f.slug);
        const title = info.title ?? 'Untitled conversation';
        if (words.length && !words.every((w) => `${title} ${cwd}`.toLowerCase().includes(w))) continue;
        const live = livenessIn(registries.get(f.profile.name)!, f.id, info.mtime, now);
        const copy = copies.get(f.id);
        out.push({
          id: f.id,
          ...(f.profile.name === MAIN ? {} : { profile: f.profile.name }),
          title,
          cwd,
          project: project.name,
          lastActivity: info.mtime,
          ...(live === 'stopped' ? {} : { running: live }),
          ...(copy ? { copy } : {}),
        });
      }
    }
    // Forget what's no longer among them, so memory stays bounded by what's on disk.
    this.index.prune(new Set(found.map((f) => f.path)));
    return out;
  }

  /** The transcript of conversation `id` in the named profile's folder (main when unnamed). */
  async find(id: string, profileName?: string): Promise<{ path: string; profile: Profile } | undefined> {
    if (!SESSION_ID.test(id)) return undefined;
    const profile = this.profiles().find((p) => p.name === (profileName ?? MAIN));
    if (!profile) return undefined;
    const path = await this.locateIn(profile, id);
    return path ? { path, profile } : undefined;
  }

  /** Where any profile keeps the transcript of `id`, main first. */
  async locate(id: string): Promise<string | undefined> {
    if (!SESSION_ID.test(id)) return undefined;
    for (const p of this.profiles()) {
      const path = await this.locateIn(p, id);
      if (path) return path;
    }
    return undefined;
  }

  private async locateIn(profile: Profile, id: string): Promise<string | undefined> {
    const projects = join(profile.dir, 'projects');
    let slugs: string[];
    try {
      slugs = await readdir(projects);
    } catch {
      return undefined;
    }
    for (const slug of slugs) {
      const path = join(projects, slug, `${id}.jsonl`);
      if (existsSync(path)) return path;
    }
    return undefined;
  }

  /** What the transcript says (for the copy's title and folder). */
  read(path: string) {
    return this.index.read(path);
  }

  /** The profile whose folder holds `path`, and its running-session registry. */
  profileOf(path: string): { profile: Profile; registry: string } | undefined {
    const profile = this.profiles().find((p) => dirname(dirname(path)) === join(p.dir, 'projects'));
    return profile && basename(path).endsWith('.jsonl') ? { profile, registry: join(profile.dir, 'sessions') } : undefined;
  }
}
