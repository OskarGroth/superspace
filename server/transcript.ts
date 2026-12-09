// Reads one Claude Code transcript (.jsonl) for display.
//
// Transcripts can be hundreds of MB, so the reader starts at the end of the file
// and scans backward only as far as the visible page needs. It follows the
// current branch of the uuid/parentUuid tree from the newest message (the leaf),
// crossing compaction boundaries through logicalParentUuid.
//
// Parallel tool calls are not a straight line in the tree: each tool_use is its
// own assistant record and some results hang off an earlier tool_use as a side
// branch. Those "parallel" records (tool-use-only assistant records and
// tool-result-only user records) are shown alongside the branch they hang off.
//
// While the session runs, appended lines either extend what is shown or, after
// a rewind, start a different branch, which replaces the page.

import { open, stat, type FileHandle } from 'node:fs/promises';
import type { ConversationEvent, Entry, Page } from '../shared/types.ts';
import { toEntries, type RawRecord } from './entries.ts';

interface Node {
  offset: number;
  length: number;
  parent?: string;
  /** Only tool_use blocks (assistant) or only tool_result blocks (user). */
  parallel: boolean;
  /** A message record that can end the branch (user, assistant or system). */
  leaf: boolean;
}

const LEAF_TYPES = new Set(['user', 'assistant', 'system']);
const MAX_CACHED = 20_000;
/** How far back to look for a parent that is missing from the file before treating it as the start. */
const MAX_PARENT_SEARCH = 128 * 1024 * 1024;
/** How many unshown ancestors a new record may have and still connect to what is shown. */
const MAX_CONNECT_WALK = 2000;

export interface TranscriptOptions {
  /** Branch records per page. */
  pageSize?: number;
  /** Bytes per backward read. */
  chunkSize?: number;
  /** A subagent transcript, where every record is a sidechain record. */
  sidechain?: boolean;
}

function isParallel(rec: RawRecord): boolean {
  const content = rec.message?.content;
  if (!Array.isArray(content) || content.length === 0) return false;
  const want = rec.type === 'assistant' ? 'tool_use' : rec.type === 'user' ? 'tool_result' : undefined;
  return want !== undefined && content.every((b: any) => b?.type === want);
}

export class Transcript {
  readonly path: string;
  private pageSize: number;
  private chunkSize: number;
  private sidechain: boolean;
  private nodes = new Map<string, Node>();
  private children = new Map<string, string[]>();
  private cache = new Map<string, RawRecord>();
  /** Offset of the first indexed line; everything from here to `tail` is indexed. */
  private head = 0;
  /** Offset just past the last complete line indexed. */
  private tail = 0;
  /** Records the UI has received (branch and parallel records). */
  private shown = new Set<string>();
  /** Newest message record on the shown branch. */
  private tip: string | undefined;
  /** Cursors handed out since the last reset; stale ones are refused. */
  private cursors = new Set<string>();
  private queue: Promise<unknown> = Promise.resolve();
  private loaded = false;

  constructor(path: string, options: TranscriptOptions = {}) {
    this.path = path;
    this.pageSize = options.pageSize ?? 400;
    this.chunkSize = options.chunkSize ?? 4 * 1024 * 1024;
    this.sidechain = options.sidechain ?? false;
  }

  /** Latest page of the current branch. Also resets live tracking. */
  load(): Promise<Page> {
    return this.serial(() => this.loadNow());
  }

  /** Entries before `cursor` (from a previous page). */
  earlier(cursor: string): Promise<Page> {
    return this.serial(async () => (this.cursors.has(cursor) ? this.withFile((fh) => this.collect(fh, cursor)) : { entries: [] }));
  }

  /** Reads lines appended since the last call and says how the visible conversation changed. */
  poll(): Promise<ConversationEvent | undefined> {
    return this.serial(() => this.pollNow());
  }

  private serial<T>(fn: () => Promise<T>): Promise<T> {
    const run = this.queue.then(fn, fn);
    this.queue = run.catch(() => undefined);
    return run;
  }

  private async withFile<T>(fn: (fh: FileHandle) => Promise<T>): Promise<T> {
    const fh = await open(this.path, 'r');
    try {
      return await fn(fh);
    } finally {
      await fh.close();
      this.cache.clear();
    }
  }

  private async loadNow(): Promise<Page> {
    this.nodes.clear();
    this.children.clear();
    this.shown.clear();
    this.cursors.clear();
    this.tip = undefined;
    const page = await this.withFile(async (fh) => {
      const { size } = await fh.stat();
      this.tail = await this.lastLineEnd(fh, size);
      this.head = this.tail;
      // The newest record that can be a leaf ends the current branch.
      let leaf: string | undefined;
      while (!leaf) {
        const scanned = await this.scanBack(fh);
        if (scanned === false) break;
        leaf = scanned.leaf;
      }
      this.tip = leaf;
      return leaf ? this.collect(fh, leaf) : { entries: [] };
    });
    this.loaded = true;
    return page;
  }

  private async pollNow(): Promise<ConversationEvent | undefined> {
    if (!this.loaded) return { type: 'reset', ...(await this.loadNow()) };
    let size: number;
    try {
      size = (await stat(this.path)).size;
    } catch {
      return { type: 'missing' };
    }
    if (size < this.tail) return { type: 'reset', ...(await this.loadNow()) };
    if (size === this.tail) return undefined;

    return this.withFile(async (fh) => {
      const start = this.tail;
      const buf = Buffer.alloc(size - start);
      const { bytesRead } = await fh.read(buf, 0, buf.length, start);
      const end = buf.subarray(0, bytesRead).lastIndexOf(0x0a);
      if (end < 0) return undefined;
      const { added } = this.indexLines(buf.subarray(0, end + 1), start);
      this.tail = start + end + 1;

      const append: string[] = [];
      let branchLeaf: string | undefined;
      for (const uuid of added) {
        if (this.shown.has(uuid)) continue; // Already appended as an ancestor of an earlier line.
        const node = this.nodes.get(uuid)!;
        // Walk up through records not shown yet (attachments and the like) to the nearest shown one.
        const path: string[] = [];
        let cur: string | undefined = uuid;
        while (cur && !this.shown.has(cur) && path.length < MAX_CONNECT_WALK) {
          const n = this.nodes.get(cur);
          if (!n) break;
          path.push(cur);
          cur = n.parent;
        }
        const anchor = cur && this.shown.has(cur) ? cur : undefined;
        const reachedRoot = cur === undefined;
        // It extends the conversation if it descends from the tip, or from anything shown after it.
        const extendsTip =
          this.tip === undefined
            ? reachedRoot || anchor !== undefined
            : anchor !== undefined && (anchor === this.tip || this.nodes.get(anchor)!.offset > this.nodes.get(this.tip)!.offset);
        if (extendsTip) {
          for (const p of path) this.shown.add(p);
          append.push(...path);
          if (node.leaf) {
            this.tip = uuid;
            branchLeaf = undefined;
          }
        } else if (anchor !== undefined && node.parallel && path.slice(1).every((p) => !this.nodes.get(p)!.leaf)) {
          // A parallel tool record hanging off an earlier call (possibly through non-message records).
          for (const p of path) this.shown.add(p);
          append.push(...path);
        } else if (node.leaf) {
          // Not connected to what is shown: a rewind or another branch.
          branchLeaf = uuid;
        }
      }

      if (branchLeaf) {
        this.shown.clear();
        this.cursors.clear();
        this.tip = branchLeaf;
        return { type: 'reset', ...(await this.collect(fh, branchLeaf)) } satisfies ConversationEvent;
      }
      if (append.length === 0) return undefined;
      append.sort((a, b) => this.nodes.get(a)!.offset - this.nodes.get(b)!.offset);
      const entries: Entry[] = [];
      for (const uuid of append) entries.push(...toEntries(await this.record(fh, uuid)));
      return entries.length ? ({ type: 'append', entries } satisfies ConversationEvent) : undefined;
    });
  }

  /** Walks the branch back from `from`, returning one page in chronological order. */
  private async collect(fh: FileHandle, from: string): Promise<Page> {
    const branch: string[] = [];
    const onBranch = new Set<string>();
    let cur: string | undefined = from;
    while (cur && branch.length < this.pageSize && !onBranch.has(cur)) {
      let node = this.nodes.get(cur);
      // A parent missing from the file would otherwise read the whole file: bound the search.
      const searchFrom = this.head;
      while (!node && searchFrom - this.head < MAX_PARENT_SEARCH && (await this.scanBack(fh)) !== false) node = this.nodes.get(cur);
      if (!node) {
        // Past the search limit the parent may still be further back: keep the cursor to continue.
        if (this.head <= 0) cur = undefined;
        break;
      }
      onBranch.add(cur);
      branch.push(cur);
      cur = node.parent;
    }
    // Parallel tool records hanging off the branch, and their own results.
    const page = [...branch];
    const pending = [...branch];
    const included = new Set(branch);
    while (pending.length) {
      const uuid = pending.pop()!;
      for (const child of this.children.get(uuid) ?? []) {
        if (included.has(child) || this.shown.has(child) || !this.nodes.get(child)?.parallel) continue;
        included.add(child);
        page.push(child);
        pending.push(child);
      }
    }
    page.sort((a, b) => this.nodes.get(a)!.offset - this.nodes.get(b)!.offset);
    const entries: Entry[] = [];
    for (const uuid of page) {
      this.shown.add(uuid);
      entries.push(...toEntries(await this.record(fh, uuid)));
    }
    if (cur) this.cursors.add(cur);
    return { entries, cursor: cur };
  }

  private async record(fh: FileHandle, uuid: string): Promise<RawRecord> {
    const hit = this.cache.get(uuid);
    if (hit) return hit;
    const node = this.nodes.get(uuid);
    if (!node) return {};
    const buf = Buffer.alloc(node.length);
    await fh.read(buf, 0, node.length, node.offset);
    try {
      return JSON.parse(buf.toString('utf8'));
    } catch {
      return {};
    }
  }

  /** Offset just past the last newline before `size` (ignores a line still being written). */
  private async lastLineEnd(fh: FileHandle, size: number): Promise<number> {
    let pos = size;
    while (pos > 0) {
      const start = Math.max(0, pos - 64 * 1024);
      const buf = Buffer.alloc(pos - start);
      await fh.read(buf, 0, buf.length, start);
      const i = buf.lastIndexOf(0x0a);
      if (i >= 0) return start + i + 1;
      pos = start;
    }
    return 0;
  }

  /** Indexes the chunk before `head`; false at the start of the file. */
  private async scanBack(fh: FileHandle): Promise<{ leaf?: string } | false> {
    if (this.head <= 0) return false;
    let size = this.chunkSize;
    for (;;) {
      const start = Math.max(0, this.head - size);
      const buf = Buffer.alloc(this.head - start);
      await fh.read(buf, 0, buf.length, start);
      // Unless at the file start, the first line may be cut off: begin after the first newline.
      let from = 0;
      if (start > 0) {
        const nl = buf.indexOf(0x0a);
        if (nl < 0 || nl === buf.length - 1) {
          size *= 2; // A single line longer than the chunk.
          continue;
        }
        from = nl + 1;
      }
      const { leaf } = this.indexLines(buf.subarray(from), start + from);
      this.head = start + from;
      return { leaf };
    }
  }

  /** Indexes complete lines; returns their uuids in order and the newest leaf candidate. */
  private indexLines(buf: Buffer, base: number): { added: string[]; leaf?: string } {
    const added: string[] = [];
    let leaf: string | undefined;
    let pos = 0;
    while (pos < buf.length) {
      let nl = buf.indexOf(0x0a, pos);
      if (nl < 0) nl = buf.length;
      const length = nl - pos;
      if (length > 1) {
        let rec: RawRecord | undefined;
        try {
          rec = JSON.parse(buf.toString('utf8', pos, nl));
        } catch {
          rec = undefined;
        }
        const uuid = rec?.uuid;
        if (rec && typeof uuid === 'string' && !this.nodes.has(uuid)) {
          const p = rec.parentUuid ?? rec.logicalParentUuid ?? undefined;
          const parent = typeof p === 'string' ? p : undefined;
          const isLeaf = LEAF_TYPES.has(rec.type) && !!rec.isSidechain === this.sidechain;
          this.nodes.set(uuid, { offset: base + pos, length, parent, parallel: isParallel(rec), leaf: isLeaf });
          if (parent) {
            const list = this.children.get(parent);
            if (list) list.push(uuid);
            else this.children.set(parent, [uuid]);
          }
          if (this.cache.size < MAX_CACHED) this.cache.set(uuid, rec);
          added.push(uuid);
          if (isLeaf) leaf = uuid;
        }
      }
      pos = nl + 1;
    }
    return { added, leaf };
  }
}
